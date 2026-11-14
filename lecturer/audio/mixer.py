"""Channel routing, source mixing and dependency-free audio resampling."""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np

from lecturer.audio.capture import AudioCapturePlan


@dataclass(frozen=True)
class RoutedAudio:
    """Source-separated mono stems and the mono stream sent to Whisper."""

    system: np.ndarray
    mic: np.ndarray
    mixed: np.ndarray

    @property
    def stereo(self) -> np.ndarray:
        """Return ``system`` on the left and ``mic`` on the right."""

        return np.column_stack((self.system, self.mic))


class AudioFrameMixer:
    def __init__(self, plan: AudioCapturePlan):
        self.plan = plan

    @staticmethod
    def _downmix(frames: np.ndarray, channels: tuple[int, ...]) -> np.ndarray:
        if not channels:
            return np.zeros(len(frames), dtype=np.float32)
        return np.mean(frames[:, channels], axis=1, dtype=np.float32)

    def route(self, frames: np.ndarray) -> RoutedAudio:
        """Split an aggregate frame and produce a softly limited mono mix."""

        if frames.ndim != 2 or frames.shape[1] < self.plan.input_channels:
            raise ValueError(
                f"Expected (*, {self.plan.input_channels}) audio, got {frames.shape}"
            )

        system = self._downmix(frames, self.plan.system_channels)
        mic = self._downmix(frames, self.plan.mic_channels)
        combined = system * self.plan.system_gain + mic * self.plan.mic_gain

        # tanh is linear around normal speech levels but avoids hard clipping
        # when both sources peak at the same moment.
        mixed = np.tanh(combined).astype(np.float32, copy=False)
        return RoutedAudio(system=system, mic=mic, mixed=mixed)


def resample_audio(
    audio: np.ndarray,
    source_rate: int,
    target_rate: int,
) -> np.ndarray:
    """Resample mono or multichannel float audio using linear interpolation.

    CoreAudio blocks are short (0.1 s by default), so this lightweight
    resampler is sufficient for speech and avoids a native dependency. The
    source stems are resampled before both WAV persistence and Whisper.
    """

    audio = np.asarray(audio, dtype=np.float32)
    if source_rate == target_rate or len(audio) == 0:
        return audio.copy()
    if source_rate <= 0 or target_rate <= 0:
        raise ValueError("sample rates must be positive")

    target_length = max(1, round(len(audio) * target_rate / source_rate))
    source_positions = np.arange(len(audio), dtype=np.float64)
    target_positions = np.arange(target_length, dtype=np.float64) * (
        source_rate / target_rate
    )
    target_positions = np.minimum(target_positions, len(audio) - 1)

    if audio.ndim == 1:
        return np.interp(target_positions, source_positions, audio).astype(np.float32)
    if audio.ndim == 2:
        channels = [
            np.interp(target_positions, source_positions, audio[:, index])
            for index in range(audio.shape[1])
        ]
        return np.column_stack(channels).astype(np.float32)
    raise ValueError(f"Expected one- or two-dimensional audio, got {audio.shape}")


def float_to_pcm16(audio: np.ndarray) -> np.ndarray:
    """Convert normalized float audio to little-endian signed PCM16."""

    return (np.clip(audio, -1.0, 1.0) * 32767.0).astype("<i2")
