"""Streaming capture, source mixing and faster-whisper transcription."""

from __future__ import annotations

import logging
import queue
import sys
import threading
import time
import wave
from dataclasses import dataclass, field
from dataclasses import replace
from pathlib import Path

import numpy as np
import sounddevice as sd
from faster_whisper import WhisperModel

from lecturer.audio.capture import AudioCapturePlan, validate_capture_plan
from lecturer.audio.mixer import AudioFrameMixer, float_to_pcm16, resample_audio
from lecturer.audio.native import NativeInputStream
from lecturer.config import WhisperConfig, settings

logger = logging.getLogger(__name__)


@dataclass
class TranscriptSegment:
    timestamp_seconds: float
    text: str

    @property
    def timecode(self) -> str:
        minutes = int(self.timestamp_seconds // 60)
        seconds = int(self.timestamp_seconds % 60)
        return f"[{minutes:02d}:{seconds:02d}]"

    def __str__(self) -> str:
        return f"{self.timecode} {self.text}"


@dataclass
class TranscriptResult:
    segments: list[TranscriptSegment] = field(default_factory=list)
    duration_seconds: float = 0.0

    @property
    def text(self) -> str:
        return "\n".join(str(segment) for segment in self.segments)


class RealtimeTranscriber:
    """Transcribe a logical audio plan in near real time.

    Capture happens at the CoreAudio device rate. The channel router produces
    separate system/microphone stems, saves them as stereo when requested, and
    sends a mono mix resampled to 16 kHz (configurable) to Whisper.
    """

    def __init__(
        self,
        capture_plan: AudioCapturePlan,
        cfg: WhisperConfig = settings.whisper,
        sample_rate: int = settings.audio.sample_rate,
        audio_path: Path | None = None,
        on_segment=None,
        on_ready=None,
        on_capture_state=None,
    ):
        self.capture_plan = capture_plan
        self.device_name = capture_plan.device_name
        self.cfg = cfg
        self.sample_rate = sample_rate
        self.audio_path = audio_path
        self.on_segment = on_segment
        self.on_ready = on_ready
        self.on_capture_state = on_capture_state

        self._stop_event = threading.Event()
        self.result = TranscriptResult()
        self._model: WhisperModel | None = None
        self._auto_stopped = False
        self.native_stream = None

    def stop(self) -> None:
        self._stop_event.set()
        if self.native_stream:
            self.native_stream.close()

    def _load_model(self) -> WhisperModel:
        import os

        model_path = os.path.expanduser(self.cfg.model_path)
        if not os.path.exists(model_path):
            raise FileNotFoundError(
                f"Локальная модель Whisper не найдена: {model_path}"
            )
        logger.info(
            "Загружаем Whisper: %s (device=%s, compute_type=%s)",
            model_path,
            self.cfg.device,
            self.cfg.compute_type,
        )
        model = WhisperModel(
            model_path,
            device=self.cfg.device,
            compute_type=self.cfg.compute_type,
        )
        logger.info("Whisper загружен.")
        return model

    def _process_segment(
        self,
        audio: np.ndarray,
        total_samples: int,
        min_speech_samples: int,
    ) -> None:
        if len(audio) < min_speech_samples:
            return
        segments, _info = self._model.transcribe(
            audio,
            language=self.cfg.language,
            beam_size=self.cfg.beam_size,
            temperature=self.cfg.temperature,
            vad_filter=True,
            condition_on_previous_text=False,
        )
        text = " ".join(s.text.strip() for s in segments if s.text.strip()).strip()
        if not text:
            return
        segment = TranscriptSegment(
            timestamp_seconds=total_samples / self.sample_rate,
            text=text,
        )
        self.result.segments.append(segment)
        logger.info(str(segment))
        if self.on_segment:
            self.on_segment(segment)

    def _open_stem_file(self) -> wave.Wave_write | None:
        if self.audio_path is None:
            return None
        self.audio_path.parent.mkdir(parents=True, exist_ok=True)
        wav = wave.open(str(self.audio_path), "wb")
        wav.setnchannels(2)  # left=system, right=microphone
        wav.setsampwidth(2)
        wav.setframerate(self.sample_rate)
        return wav

    def start(self) -> TranscriptResult:
        """Block until ``stop()``, auto-stop, or ``KeyboardInterrupt``."""

        self._model = self._load_model()
        if self._stop_event.is_set():
            return self.result
        if settings.audio.capture_backend == "native":
            self.native_stream = NativeInputStream(self.capture_plan.mode.value, settings.audio.mic_device_name, on_state=self.on_capture_state)
            capture_rate = self.native_stream.prepare()
            self.device_name = "CoreAudio native"
            self.capture_plan = replace(self.capture_plan, input_channels=2,
                                        system_channels=(0,), mic_channels=(1,))
            device_id = None
        else:
            device_id, capture_rate = validate_capture_plan(self.capture_plan)
        mixer = AudioFrameMixer(self.capture_plan)

        capture_block_size = max(1, int(capture_rate * self.cfg.block_duration))
        min_speech_samples = int(self.sample_rate * self.cfg.min_speech_duration)
        silence_samples = int(self.sample_rate * self.cfg.silence_duration)
        max_segment_samples = int(self.sample_rate * self.cfg.max_segment_duration)
        auto_stop_samples = (
            int(self.sample_rate * self.cfg.auto_stop_silence_sec)
            if self.cfg.auto_stop_silence_sec > 0
            else 0
        )

        # Allow a buffered native pipe to catch up in a burst after scheduling
        # delays, without immediately overflowing the transcription queue.
        queue_blocks = max(10, min(
            int(120 / max(self.cfg.block_duration, .01)),
            (64 * 1024 * 1024) // max(1, capture_block_size * self.capture_plan.input_channels * 4),
        ))
        audio_queue: queue.Queue[tuple[np.ndarray, bool]] = queue.Queue(maxsize=queue_blocks)

        def callback(indata, frames, time_info, status):
            reconnect_gap = isinstance(status, str) and status == "reconnect_gap"
            if status and not reconnect_gap:
                print(f"Audio status: {status}", file=sys.stderr)
            try:
                audio_queue.put_nowait((indata.copy(), reconnect_gap))
            except queue.Full:
                logger.error("Audio queue overflow: dropping one block")

        speech_buffer = np.array([], dtype=np.float32)
        recording_speech = False
        silence_counter = 0
        no_speech_samples = 0
        total_audio_samples = 0
        started_at = time.time()
        stem_file = self._open_stem_file()

        logger.info(
            "Слушаем %s: capture=%s Hz/%s ch, whisper=%s Hz%s",
            self.device_name,
            capture_rate,
            self.capture_plan.input_channels,
            self.sample_rate,
            (
                f", авто-стоп через {self.cfg.auto_stop_silence_sec:.0f}с тишины"
                if auto_stop_samples
                else ""
            ),
        )

        try:
            if self.native_stream:
                self.native_stream.callback = callback
                self.native_stream.blocksize = capture_block_size
            with (self.native_stream or sd.InputStream(
                samplerate=capture_rate,
                blocksize=capture_block_size,
                device=device_id,
                channels=self.capture_plan.input_channels,
                dtype="float32",
                callback=callback,
            )):
                if self.on_ready and not self._stop_event.is_set():
                    self.on_ready()
                while not self._stop_event.is_set():
                    if self.native_stream and self.native_stream.error:
                        raise self.native_stream.error
                    try:
                        frames, reconnect_gap = audio_queue.get(timeout=0.2)
                    except queue.Empty:
                        continue

                    routed = mixer.route(frames)
                    mixed = resample_audio(routed.mixed, capture_rate, self.sample_rate)
                    stems = resample_audio(
                        routed.stereo, capture_rate, self.sample_rate
                    )
                    if stem_file is not None:
                        stem_file.writeframes(float_to_pcm16(stems).tobytes())

                    total_audio_samples += len(mixed)
                    if reconnect_gap:
                        if len(speech_buffer):
                            self._process_segment(speech_buffer, total_audio_samples - len(mixed), min_speech_samples)
                        speech_buffer = np.array([], dtype=np.float32)
                        recording_speech = False
                        silence_counter = 0
                        no_speech_samples = 0
                        continue
                    rms = float(np.sqrt(np.mean(np.square(mixed))))
                    is_speech = rms > self.cfg.silence_threshold

                    if is_speech:
                        speech_buffer = (
                            mixed.copy()
                            if not recording_speech
                            else np.concatenate((speech_buffer, mixed))
                        )
                        recording_speech = True
                        silence_counter = 0
                        no_speech_samples = 0
                        if len(speech_buffer) >= max_segment_samples:
                            self._process_segment(
                                speech_buffer, total_audio_samples, min_speech_samples
                            )
                            speech_buffer = np.array([], dtype=np.float32)
                            recording_speech = False
                    else:
                        if recording_speech:
                            speech_buffer = np.concatenate((speech_buffer, mixed))
                            silence_counter += len(mixed)
                            if silence_counter >= silence_samples:
                                self._process_segment(
                                    speech_buffer,
                                    total_audio_samples,
                                    min_speech_samples,
                                )
                                speech_buffer = np.array([], dtype=np.float32)
                                recording_speech = False
                                silence_counter = 0

                        if auto_stop_samples:
                            no_speech_samples += len(mixed)
                            if no_speech_samples >= auto_stop_samples:
                                logger.info(
                                    "Авто-стоп: %.0f секунд без речи.",
                                    self.cfg.auto_stop_silence_sec,
                                )
                                self._auto_stopped = True
                                self._stop_event.set()
        except KeyboardInterrupt:
            logger.info("Остановка по Ctrl+C...")
        finally:
            self.result.duration_seconds = total_audio_samples / self.sample_rate
            if stem_file is not None:
                stem_file.close()
            if len(speech_buffer) > 0:
                logger.info("Обрабатываем последний фрагмент...")
                self._process_segment(
                    speech_buffer, total_audio_samples, min_speech_samples
                )

        self.result.duration_seconds = total_audio_samples / self.sample_rate
        logger.info(
            "Транскрибация завершена: %.1f сек. записи, %.1f сек. работы, %s фрагментов",
            self.result.duration_seconds,
            time.time() - started_at,
            len(self.result.segments),
        )
        return self.result


def transcribe_audio_file(
    audio_file: str,
    cfg: WhisperConfig = settings.whisper,
    beam_size: int = 5,
) -> TranscriptResult:
    """Batch-transcribe an existing audio file."""

    import os

    model_path = os.path.expanduser(cfg.model_path)
    logger.info("Транскрибируем файл %s моделью %s", audio_file, model_path)
    model = WhisperModel(model_path, device=cfg.device, compute_type=cfg.compute_type)
    raw_segments, _info = model.transcribe(
        audio_file,
        beam_size=beam_size,
        language=cfg.language,
        vad_filter=True,
    )
    result = TranscriptResult()
    for segment in raw_segments:
        text = segment.text.strip()
        if text:
            result.segments.append(
                TranscriptSegment(timestamp_seconds=segment.start, text=text)
            )
    if result.segments:
        result.duration_seconds = result.segments[-1].timestamp_seconds
    logger.info("Готово: %s сегментов", len(result.segments))
    return result
