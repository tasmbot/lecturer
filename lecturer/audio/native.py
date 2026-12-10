"""Supervised CoreAudio capture; route changes keep one stable PCM timeline."""
import json
import logging
import os
import select
import subprocess
import threading
import time

import numpy as np

from lecturer.audio.mixer import resample_audio

logger = logging.getLogger(__name__)
RECONNECT_EXIT = 75


class NativeInputStream:
    def __init__(self, mode, microphone, helper=None, on_state=None):
        self.helper = helper or os.environ.get("LECTURER_NATIVE_HELPER", "")
        self.mode = mode
        self.microphone = microphone
        self.on_state = on_state or (lambda state: None)
        self.process = None
        self.error = None
        self.closed = False
        self.cancelled = threading.Event()
        self.route_changed = threading.Event()
        self.messages = bytearray()
        self.callback = None
        self.blocksize = 0
        self.reconnecting = False
        self.reconnect_count = 0
        self.gap_seconds = 0.0

    def _stderr(self, process):
        for line in process.stderr:
            self.messages.extend(line)
            del self.messages[:-8192]
            if line.startswith(b"PCM backlog exceeded memory limit:"):
                logger.warning(line.decode(errors="replace").strip())
            if line.startswith(b"LECTURER_RECONNECT "):
                self.route_changed.set()

    def _launch(self, deadline):
        if self.closed:
            raise RuntimeError("Запуск записи отменён")
        self.messages.clear()
        self.route_changed.clear()
        process = subprocess.Popen(
            [self.helper, self.mode, self.microphone],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        self.process = process
        self.stderr_thread = threading.Thread(target=self._stderr, args=(process,), daemon=True)
        self.stderr_thread.start()
        try:
            header = bytearray()
            while not header.endswith(b"\n"):
                if self.closed:
                    raise RuntimeError("Запуск записи отменён")
                if time.monotonic() > deadline:
                    raise RuntimeError("Ожидание CoreAudio истекло. Проверьте подключение и разрешения macOS.")
                if select.select([process.stdout], [], [], 0.2)[0]:
                    byte = os.read(process.stdout.fileno(), 1)
                    if not byte:
                        self.stderr_thread.join(timeout=1)
                        raise RuntimeError(self.messages.decode(errors="replace").strip() or "Native capture failed")
                    header.extend(byte)
                    if len(header) > 4096:
                        raise RuntimeError("Invalid native audio header")
            config = json.loads(header)
            rate = int(config["sample_rate"])
            if config["channels"] != 2 or not 8000 <= rate <= 192000:
                raise RuntimeError("Unsupported native audio format")
            return rate
        except BaseException:
            self._dispose(process)
            self.stderr_thread.join(timeout=1)
            process.stderr.close()
            raise

    def prepare(self):
        if not self.helper or not os.path.isfile(self.helper):
            raise RuntimeError("Native helper not found. Пересоберите Lecturer.app или выберите BlackHole.")
        try:
            self.output_rate = self._launch(time.monotonic() + 120)
            return self.output_rate
        except BaseException:
            self.close()
            raise

    def __enter__(self):
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()
        return self

    def _recover(self, old_process):
        if not self.reconnecting:
            self.reconnecting = True
            self.recovery_deadline = time.monotonic() + 20
            self.reconnect_count += 1
            logger.info("Audio device changed; reconnecting capture")
            self.on_state("reconnecting")
        last_error = self.messages.decode(errors="replace").strip()
        self._dispose(old_process)
        self.stderr_thread.join(timeout=1)
        old_process.stderr.close()
        deadline = self.recovery_deadline
        while not self.cancelled.wait(0.3):
            if time.monotonic() >= deadline:
                raise RuntimeError(f"Не удалось восстановить аудио за 20 секунд: {last_error}")
            try:
                return self._launch(deadline)
            except Exception as exc:
                last_error = exc
        raise RuntimeError("Переподключение отменено")

    def _emit_gap(self, seconds):
        # Missing audio cannot be recovered. Silence keeps WAV/transcript
        # timestamps aligned, without treating a reconnect as VAD auto-stop.
        count = round(seconds * self.output_rate)
        self.gap_seconds += count / self.output_rate
        while count > 0 and not self.closed:
            # A long reconnect must not flood the bounded transcriber queue
            # with hundreds of tiny silence blocks before it catches up.
            n = min(count, self.output_rate)
            self.callback(np.zeros((n, 2), dtype=np.float32), n, None, "reconnect_gap")
            count -= n

    def _read(self):
        source_rate = self.output_rate
        last_delivery = None
        last_data = time.monotonic()
        pending = bytearray()
        try:
            while not self.closed:
                process = self.process
                if self.route_changed.is_set():
                    source_rate = self._recover(process)
                    pending.clear()
                    last_data = time.monotonic()
                    continue
                source_blocksize = max(1, round(self.blocksize * source_rate / self.output_rate))
                if not select.select([process.stdout], [], [], 0.2)[0]:
                    if time.monotonic() - last_data > 15:
                        raise RuntimeError("CoreAudio перестал передавать аудио; проверьте устройство и разрешения macOS.")
                    continue
                data = os.read(process.stdout.fileno(), source_blocksize * 8)
                if not data:
                    if self.closed:
                        break
                    code = process.wait()
                    self.stderr_thread.join(timeout=1)
                    if code == RECONNECT_EXIT or self.reconnecting:
                        source_rate = self._recover(process)
                        pending.clear()
                        last_data = time.monotonic()
                        continue
                    raise RuntimeError(self.messages.decode(errors="replace").strip() or "Native audio stream stopped unexpectedly")
                last_data = time.monotonic()
                pending.extend(data)
                size = source_blocksize * 8
                if len(pending) < size:
                    continue
                data = bytes(pending[:size])
                del pending[:size]
                frames = np.frombuffer(data, dtype="<f4").reshape(-1, 2)
                frames = resample_audio(frames, source_rate, self.output_rate)
                if self.reconnecting:
                    # Subtract the first block's duration: it is real captured
                    # audio and must not also be counted as missing time.
                    gap = max(0, time.monotonic() - last_delivery - len(frames) / self.output_rate) if last_delivery else 0
                    self._emit_gap(gap)
                    self.reconnecting = False
                    self.on_state("recording")
                    logger.info("Audio reconnected: input=%s Hz, output=%s Hz, gap=%.2fs", source_rate, self.output_rate, gap)
                self.callback(frames, len(frames), None, None)
                last_delivery = time.monotonic()
        except Exception as exc:
            if not self.closed:
                self.error = exc

    @staticmethod
    def _dispose(process):
        if process:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            process.stdout.close()
            # stderr is drained by its own reader; close after process exit.

    def close(self):
        self.closed = True
        self.cancelled.set()
        self._dispose(self.process)
        for thread in (getattr(self, "thread", None), getattr(self, "stderr_thread", None)):
            if thread and thread is not threading.current_thread():
                thread.join(timeout=2)
        if self.process:
            self.process.stderr.close()

    def __exit__(self, *_):
        self.close()
