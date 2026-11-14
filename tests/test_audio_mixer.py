import numpy as np

from lecturer.audio.capture import AudioCapturePlan, AudioSourceMode
from lecturer.audio.mixer import AudioFrameMixer, float_to_pcm16, resample_audio


def test_aggregate_channels_are_routed_and_mixed():
    plan = AudioCapturePlan(
        mode=AudioSourceMode.BOTH,
        device_name="Lecturer Aggregate",
        input_channels=3,
        mic_channels=(0,),
        system_channels=(1, 2),
    )
    frames = np.array([[0.25, 0.4, 0.6], [-0.25, -0.4, -0.6]], dtype=np.float32)

    routed = AudioFrameMixer(plan).route(frames)

    np.testing.assert_allclose(routed.mic, [0.25, -0.25])
    np.testing.assert_allclose(routed.system, [0.5, -0.5])
    np.testing.assert_allclose(routed.mixed, np.tanh([0.75, -0.75]))
    np.testing.assert_allclose(routed.stereo[:, 0], routed.system)
    np.testing.assert_allclose(routed.stereo[:, 1], routed.mic)


def test_missing_source_becomes_silence():
    plan = AudioCapturePlan(
        mode=AudioSourceMode.MIC,
        device_name="Microphone",
        input_channels=1,
        mic_channels=(0,),
    )
    routed = AudioFrameMixer(plan).route(np.ones((4, 1), dtype=np.float32) * 0.2)
    np.testing.assert_array_equal(routed.system, np.zeros(4, dtype=np.float32))
    assert np.all(routed.mixed > 0)


def test_resampler_preserves_shape_and_duration():
    stereo = np.column_stack((np.linspace(-1, 1, 4410), np.linspace(1, -1, 4410)))
    result = resample_audio(stereo, 44100, 16000)
    assert result.shape == (1600, 2)
    assert result.dtype == np.float32


def test_pcm_conversion_clips_safely():
    pcm = float_to_pcm16(np.array([-2.0, -1.0, 0.0, 1.0, 2.0]))
    assert pcm.tolist() == [-32767, -32767, 0, 32767, 32767]
