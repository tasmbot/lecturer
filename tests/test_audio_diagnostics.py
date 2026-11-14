from unittest.mock import patch

from lecturer.audio.capture import AudioSourceMode
from lecturer.audio.diagnostics import validate_output_route


def test_direct_airpods_are_rejected_for_system_capture():
    with patch(
        "lecturer.audio.diagnostics.get_active_output_device",
        return_value="AirPods (Dmitry)",
    ):
        error = validate_output_route(AudioSourceMode.BOTH)
    assert error is not None
    assert "обходит BlackHole" in error


def test_lecturer_airpods_route_is_accepted():
    with patch(
        "lecturer.audio.diagnostics.get_active_output_device",
        return_value="Lecturer - AirPods",
    ):
        assert validate_output_route(AudioSourceMode.BOTH) is None


def test_mic_only_does_not_require_multi_output():
    with patch(
        "lecturer.audio.diagnostics.get_active_output_device",
        return_value="AirPods (Dmitry)",
    ):
        assert validate_output_route(AudioSourceMode.MIC) is None
