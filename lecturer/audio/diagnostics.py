"""Human-readable diagnostics for macOS playback and capture routing."""

from __future__ import annotations

import time

import numpy as np
import sounddevice as sd

from lecturer.audio.capture import (
    AudioCapturePlan,
    AudioSourceMode,
    build_capture_plan,
    list_audio_devices,
    validate_capture_plan,
)
from lecturer.audio.device_detector import (
    get_active_input_device,
    get_active_output_device,
)
from lecturer.audio.mixer import AudioFrameMixer
from lecturer.config import AudioConfig, settings


def validate_output_route(
    mode: AudioSourceMode,
    output_profile: str = "auto",
    audio_cfg: AudioConfig = settings.audio,
) -> str | None:
    """Return an actionable error when system audio bypasses BlackHole."""

    if mode is AudioSourceMode.MIC:
        return None

    active = get_active_output_device()
    if not active:
        return (
            "Не удалось определить системный выход. Установите SwitchAudioSource "
            "или запустите `lecturer audio-doctor`."
        )

    expected = {
        "airpods": audio_cfg.airpods_output_device_name,
        "screen": audio_cfg.screen_output_device_name,
    }.get(output_profile)
    if expected and expected.casefold() not in active.casefold():
        return f"Выбран output '{active}', но профиль {output_profile} требует '{expected}'."

    known_routes = (
        audio_cfg.airpods_output_device_name,
        audio_cfg.screen_output_device_name,
        audio_cfg.aggregate_device_name,
        audio_cfg.screen_device_name,
    )
    if not any(name.casefold() in active.casefold() for name in known_routes):
        if "airpods" in active.casefold():
            return (
                f"Звук идёт напрямую в '{active}' и обходит BlackHole. "
                f"Выберите системным выходом '{audio_cfg.airpods_output_device_name}'."
            )
        return (
            f"Системный выход '{active}' не направляет звук в BlackHole. Выберите "
            f"'{audio_cfg.screen_output_device_name}' или "
            f"'{audio_cfg.airpods_output_device_name}'."
        )
    return None


def format_audio_report(audio_cfg: AudioConfig = settings.audio) -> str:
    """Inspect routes and capture plans without loading Whisper."""

    lines = [
        "Audio doctor",
        f"Active output: {get_active_output_device() or '(unknown)'}",
        f"Active input:  {get_active_input_device() or '(unknown)'}",
        "",
        "CoreAudio devices:",
    ]
    try:
        devices = list_audio_devices()
    except Exception as exc:
        return "\n".join(lines + [f"  ERROR: {exc}"])

    for device in devices:
        lines.append(
            "  [{index:>2}] {name} | in={max_input_channels} "
            "out={max_output_channels} rate={default_samplerate}".format(**device)
        )

    lines.extend(("", "Capture plans:"))
    for mode in AudioSourceMode:
        plan = build_capture_plan(mode, audio_cfg)
        try:
            _, rate = validate_capture_plan(plan)
            state = f"OK, {rate} Hz"
        except Exception as exc:
            state = f"ERROR: {exc}"
        lines.append(
            f"  {mode.value:<6} device={plan.device_name!r} "
            f"channels={plan.input_channels} mic={plan.mic_channels} "
            f"system={plan.system_channels} -> {state}"
        )

    for mode in (AudioSourceMode.SCREEN, AudioSourceMode.BOTH):
        route_error = validate_output_route(mode, audio_cfg=audio_cfg)
        if route_error:
            lines.extend(("", f"WARNING: {route_error}"))
            break
    return "\n".join(lines)


def monitor_levels(plan: AudioCapturePlan, duration: float = 5.0) -> None:
    """Print per-source RMS levels; useful before an important meeting."""

    device_id, sample_rate = validate_capture_plan(plan)
    mixer = AudioFrameMixer(plan)
    block_size = max(1, int(sample_rate * 0.5))
    deadline = time.monotonic() + duration

    with sd.InputStream(
        samplerate=sample_rate,
        blocksize=block_size,
        device=device_id,
        channels=plan.input_channels,
        dtype="float32",
    ) as stream:
        while time.monotonic() < deadline:
            frames, overflowed = stream.read(block_size)
            routed = mixer.route(frames)
            system_rms = float(np.sqrt(np.mean(np.square(routed.system))))
            mic_rms = float(np.sqrt(np.mean(np.square(routed.mic))))
            marker = " OVERFLOW" if overflowed else ""
            print(f"system={system_rms:.5f} mic={mic_rms:.5f}{marker}")


def run_loopback_test(
    plan: AudioCapturePlan,
    output_device_name: str,
    duration: float = 1.5,
) -> tuple[float, float]:
    """Play a quiet test tone through a Multi-Output Device and measure stems.

    This does not change the macOS default output. It is intentionally an
    explicit diagnostic because the tone is also audible on the physical
    member of the Multi-Output Device.
    """

    input_id, sample_rate = validate_capture_plan(plan)
    outputs = [
        device
        for device in list_audio_devices()
        if device["max_output_channels"] > 0
        and device["name"].casefold() == output_device_name.casefold()
    ]
    if not outputs:
        raise ValueError(f"Output device '{output_device_name}' not found")
    output = outputs[0]
    sd.check_output_settings(
        device=output["index"],
        channels=2,
        samplerate=sample_rate,
        dtype="float32",
    )

    silence = int(sample_rate * 0.25)
    tone_samples = int(sample_rate * duration)
    phase = np.arange(tone_samples, dtype=np.float32) / sample_rate
    tone = 0.02 * np.sin(2 * np.pi * 880 * phase)
    mono = np.concatenate((np.zeros(silence, dtype=np.float32), tone))
    output_audio = np.column_stack((mono, mono))
    recording = sd.playrec(
        output_audio,
        samplerate=sample_rate,
        channels=plan.input_channels,
        device=(input_id, output["index"]),
        dtype="float32",
        blocking=True,
    )
    routed = AudioFrameMixer(plan).route(recording[silence:])
    system_rms = float(np.sqrt(np.mean(np.square(routed.system))))
    mic_rms = float(np.sqrt(np.mean(np.square(routed.mic))))
    return system_rms, mic_rms
