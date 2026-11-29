"""Binary PCM bridge to the bundled CoreAudio helper (macOS 14.2+)."""
import json
import os
import select
import subprocess
import threading
import time

import numpy as np


class NativeInputStream:
    def __init__(self, mode, microphone, helper=None):
        self.helper = helper or os.environ.get("LECTURER_NATIVE_HELPER", "")
        self.mode = mode
        self.microphone = microphone
        self.process = None
        self.error = None
        self.closed = False
        self.messages = bytearray()
        self.callback = None
        self.blocksize = 0

    def _stderr(self):
        for line in self.process.stderr:
            self.messages.extend(line)
            del self.messages[:-8192]

    def prepare(self):
        if not self.helper or not os.path.isfile(self.helper):
            raise RuntimeError("Native helper not found. Пересоберите Lecturer.app или выберите BlackHole.")
        self.process = subprocess.Popen(
            [self.helper, self.mode, self.microphone],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        self.stderr_thread = threading.Thread(target=self._stderr, daemon=True)
        self.stderr_thread.start()
        try:
            deadline = time.monotonic() + 120
            # Read from the unbuffered fd so the PCM after the header remains
            # in the pipe; a buffered readline can hide bytes from select().
            header = bytearray()
            while not header.endswith(b"\n"):
                if self.closed:
                    raise RuntimeError("Запуск записи отменён")
                if time.monotonic() > deadline:
                    raise RuntimeError("Ожидание разрешения CoreAudio истекло. Проверьте настройки конфиденциальности macOS.")
                if select.select([self.process.stdout], [], [], 0.2)[0]:
                    byte = os.read(self.process.stdout.fileno(), 1)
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
            self.close()
            raise

    def __enter__(self):
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()
        return self

    def _read(self):
        try:
            while not self.closed:
                data = self.process.stdout.read(self.blocksize * 8)
                if not data:
                    if not self.closed:
                        self.stderr_thread.join(timeout=1)
                        raise RuntimeError(self.messages.decode(errors="replace").strip() or "Native audio stream stopped unexpectedly")
                    break
                if len(data) % 8:
                    raise RuntimeError("Truncated native audio frame")
                frames = np.frombuffer(data, dtype="<f4").reshape(-1, 2)
                self.callback(frames, len(frames), None, None)
        except Exception as exc:
            if not self.closed:
                self.error = exc

    def close(self):
        self.closed = True
        if self.process:
            if self.process.poll() is None:
                self.process.terminate()
                try:
                    self.process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait()
            for thread in (getattr(self, "thread", None), getattr(self, "stderr_thread", None)):
                if thread:
                    thread.join(timeout=1)
            self.process.stdout.close()
            self.process.stderr.close()

    def __exit__(self, *_):
        self.close()
