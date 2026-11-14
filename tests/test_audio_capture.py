from dataclasses import replace

import pytest

from lecturer.audio.capture import (
    AudioSourceMode,
    build_capture_plan,
    find_audio_device,
)
from lecturer.config import AudioConfig


def test_both_plan_uses_configured_aggregate_layout():
    config = replace(
        AudioConfig(),
        aggregate_mic_channels=(2,),
        aggregate_system_channels=(0, 1),
    )
    plan = build_capture_plan(AudioSourceMode.BOTH, config)
    assert plan.device_name == config.aggregate_device_name
    assert plan.input_channels == 3
    assert plan.mic_channels == (2,)
    assert plan.system_channels == (0, 1)


def test_find_device_prefers_exact_input(monkeypatch):
    devices = [
        {
            "name": "Lecturer Aggregate Monitor",
            "max_input_channels": 2,
            "max_output_channels": 0,
            "default_samplerate": 48000,
        },
        {
            "name": "Lecturer Aggregate",
            "max_input_channels": 3,
            "max_output_channels": 4,
            "default_samplerate": 44100,
        },
    ]
    monkeypatch.setattr("lecturer.audio.capture.sd.query_devices", lambda: devices)
    assert find_audio_device("Lecturer Aggregate") == 1


def test_output_only_device_is_not_an_input(monkeypatch):
    devices = [
        {
            "name": "Lecturer - AirPods",
            "max_input_channels": 0,
            "max_output_channels": 2,
            "default_samplerate": 48000,
        }
    ]
    monkeypatch.setattr("lecturer.audio.capture.sd.query_devices", lambda: devices)
    assert find_audio_device("Lecturer - AirPods") is None


def test_localized_builtin_microphone_name(monkeypatch):
    devices = [
        {
            "name": "Микрофон MacBook Pro",
            "max_input_channels": 1,
            "max_output_channels": 0,
            "default_samplerate": 44100,
        }
    ]
    monkeypatch.setattr("lecturer.audio.capture.sd.query_devices", lambda: devices)
    assert find_audio_device("MacBook Pro Microphone") == 0


def test_invalid_aggregate_channel_is_rejected():
    config = replace(AudioConfig(), aggregate_mic_channels=(-1,))
    with pytest.raises(ValueError, match="non-negative"):
        build_capture_plan(AudioSourceMode.BOTH, config)
