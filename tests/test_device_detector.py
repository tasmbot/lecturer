from unittest.mock import patch

from lecturer.audio.device_detector import detect_source_mode
from lecturer.config import AudioConfig


def test_native_default_device_without_homebrew(monkeypatch):
    from lecturer.audio.device_detector import get_active_output_device
    monkeypatch.setattr("lecturer.audio.device_detector.shutil.which", lambda _: None)
    monkeypatch.setattr("sounddevice.query_devices", lambda **kwargs: {"name": "Lecturer - AirPods"})
    assert get_active_output_device() == "Lecturer - AirPods"


def test_airpods_multi_output_captures_from_aggregate():
    config = AudioConfig()
    with (
        patch(
            "lecturer.audio.device_detector.get_active_output_device",
            return_value="Lecturer - AirPods",
        ),
        patch(
            "lecturer.audio.device_detector.get_active_input_device",
            return_value="MacBook Pro Microphone",
        ),
    ):
        assert detect_source_mode(config.device_mode_map) == (
            "both",
            "Lecturer Aggregate",
        )


def test_unknown_output_uses_configured_fallback():
    with (
        patch(
            "lecturer.audio.device_detector.get_active_output_device",
            return_value="Unknown Speakers",
        ),
        patch(
            "lecturer.audio.device_detector.get_active_input_device",
            return_value="Unknown Microphone",
        ),
    ):
        assert detect_source_mode(
            {}, fallback_mode="screen", fallback_device="BlackHole 2ch"
        ) == ("screen", "BlackHole 2ch")
