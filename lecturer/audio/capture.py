"""CoreAudio device selection and logical capture plans.

Playback and capture are deliberately separate concepts:

* ``Lecturer - AirPods`` / ``Lecturer - Screen`` are Multi-Output Devices.
  They route meeting audio to BlackHole and headphones/speakers.
* ``BlackHole 2ch``, a microphone, and ``Lecturer Aggregate`` are inputs.
  Only these devices may be opened through :class:`sounddevice.InputStream`.
"""

from __future__ import annotations

import enum
import logging
from dataclasses import dataclass

import sounddevice as sd

from lecturer.audio.device_detector import detect_source_mode
from lecturer.config import AudioConfig, settings

logger = logging.getLogger(__name__)


class AudioSourceMode(str, enum.Enum):
    """What should be captured, independent from the playback destination."""

    SCREEN = "screen"
    MIC = "mic"
    BOTH = "both"


@dataclass(frozen=True)
class AudioCapturePlan:
    """A device plus the channel layout needed to build source stems."""

    mode: AudioSourceMode
    device_name: str
    input_channels: int
    mic_channels: tuple[int, ...] = ()
    system_channels: tuple[int, ...] = ()
    capture_sample_rate: int = 0  # 0 = native CoreAudio rate
    mic_gain: float = 1.0
    system_gain: float = 1.0


def device_name_for_mode(
    mode: AudioSourceMode,
    audio_cfg: AudioConfig = settings.audio,
    detected_device: str | None = None,
) -> str:
    """Return an *input* device for a logical source mode."""

    if detected_device:
        return detected_device
    if mode is AudioSourceMode.SCREEN:
        return audio_cfg.screen_device_name
    if mode is AudioSourceMode.MIC:
        return audio_cfg.mic_device_name
    if mode is AudioSourceMode.BOTH:
        return audio_cfg.aggregate_device_name
    raise ValueError(f"Неизвестный режим источника звука: {mode}")


def build_capture_plan(
    mode: AudioSourceMode,
    audio_cfg: AudioConfig = settings.audio,
    detected_device: str | None = None,
) -> AudioCapturePlan:
    """Build the channel router configuration for ``mode``.

    Aggregate channel numbers are zero-based and configurable because their
    order is defined in Audio MIDI Setup, not by Lecturer.
    """

    device_name = device_name_for_mode(mode, audio_cfg, detected_device)
    if mode is AudioSourceMode.SCREEN:
        return AudioCapturePlan(
            mode=mode,
            device_name=device_name,
            input_channels=2,
            system_channels=(0, 1),
            capture_sample_rate=audio_cfg.capture_sample_rate,
            system_gain=audio_cfg.system_gain,
        )
    if mode is AudioSourceMode.MIC:
        return AudioCapturePlan(
            mode=mode,
            device_name=device_name,
            input_channels=1,
            mic_channels=(0,),
            capture_sample_rate=audio_cfg.capture_sample_rate,
            mic_gain=audio_cfg.mic_gain,
        )

    all_channels = (
        audio_cfg.aggregate_mic_channels + audio_cfg.aggregate_system_channels
    )
    if not all_channels or min(all_channels) < 0:
        raise ValueError("Aggregate channel indexes must be non-negative")
    return AudioCapturePlan(
        mode=mode,
        device_name=device_name,
        input_channels=max(all_channels) + 1,
        mic_channels=audio_cfg.aggregate_mic_channels,
        system_channels=audio_cfg.aggregate_system_channels,
        capture_sample_rate=audio_cfg.capture_sample_rate,
        mic_gain=audio_cfg.mic_gain,
        system_gain=audio_cfg.system_gain,
    )


def auto_detect_mode(
    audio_cfg: AudioConfig = settings.audio,
) -> tuple[AudioSourceMode, str]:
    """Resolve capture mode/device from the current macOS output route."""

    fallback_mode = AudioSourceMode(audio_cfg.source_mode)
    fallback_device = device_name_for_mode(fallback_mode, audio_cfg)
    mode_str, device_name = detect_source_mode(
        audio_cfg.device_mode_map,
        fallback_mode=fallback_mode.value,
        fallback_device=fallback_device,
    )
    mode = AudioSourceMode(mode_str)
    logger.info("Автоопределён режим: %s, устройство: %s", mode.value, device_name)
    return mode, device_name


def list_audio_devices() -> list[dict]:
    """Return compact information about every CoreAudio device."""

    return [
        {
            "index": idx,
            "name": device["name"],
            "max_input_channels": int(device["max_input_channels"]),
            "max_output_channels": int(device["max_output_channels"]),
            "default_samplerate": int(device["default_samplerate"]),
        }
        for idx, device in enumerate(sd.query_devices())
    ]


def list_input_devices() -> list[dict]:
    return [d for d in list_audio_devices() if d["max_input_channels"] > 0]


def find_audio_device(device_name: str) -> int | None:
    """Find an input device, preferring an exact name over a unique partial match."""

    devices = list_audio_devices()
    inputs = [d for d in devices if d["max_input_channels"] > 0]
    needle = device_name.casefold()

    exact = [d for d in inputs if d["name"].casefold() == needle]
    if exact:
        return exact[0]["index"]

    partial = [d for d in inputs if needle in d["name"].casefold()]
    if len(partial) == 1:
        return partial[0]["index"]
    if len(partial) > 1:
        names = ", ".join(d["name"] for d in partial)
        raise ValueError(
            f"Имя входного устройства '{device_name}' неоднозначно: {names}. "
            "Укажите точное имя в .env."
        )

    # CoreAudio localizes built-in device names. A config written on an
    # English system ("MacBook Pro Microphone") must still find
    # "Микрофон MacBook Pro" on a Russian system.
    ignored_words = {"microphone", "mic", "микрофон"}
    stable_words = [word for word in needle.split() if word not in ignored_words]
    localized = [
        d
        for d in inputs
        if stable_words and all(word in d["name"].casefold() for word in stable_words)
    ]
    if len(localized) == 1:
        logger.info("Сопоставлено локализованное устройство: %s", localized[0]["name"])
        return localized[0]["index"]

    output_only = [d for d in devices if d["name"].casefold() == needle]
    if output_only:
        logger.error(
            "Устройство '%s' имеет 0 входных каналов. Это выход, а не источник записи.",
            device_name,
        )
    else:
        logger.error("Входное устройство '%s' не найдено.", device_name)
    return None


def validate_capture_plan(plan: AudioCapturePlan) -> tuple[int, int]:
    """Validate a plan and return ``(device_id, actual_sample_rate)``."""

    device_id = find_audio_device(plan.device_name)
    if device_id is None:
        available = ", ".join(d["name"] for d in list_input_devices()) or "нет"
        raise ValueError(
            f"Устройство записи '{plan.device_name}' недоступно. "
            f"Доступные входы: {available}"
        )

    device = sd.query_devices(device_id)
    available_channels = int(device["max_input_channels"])
    if available_channels < plan.input_channels:
        raise ValueError(
            f"'{plan.device_name}' имеет {available_channels} входных каналов, "
            f"но для режима {plan.mode.value} требуется {plan.input_channels}. "
            "Проверьте порядок устройств в Audio MIDI Setup."
        )

    sample_rate = plan.capture_sample_rate or int(device["default_samplerate"])
    sd.check_input_settings(
        device=device_id,
        channels=plan.input_channels,
        samplerate=sample_rate,
        dtype="float32",
    )
    return device_id, sample_rate
