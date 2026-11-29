"""A reconnect gap preserves time but must not trigger silence auto-stop."""
from dataclasses import replace
from types import SimpleNamespace

import numpy as np

from lecturer.audio.capture import AudioSourceMode, build_capture_plan
from lecturer.transcribe import whisper_engine as engine


def test_reconnect_gap_keeps_both_speech_segments_and_timeline(monkeypatch):
    class Native:
        error = None

        def __init__(self, *_args, **_kwargs):
            pass

        def prepare(self):
            return 48000

        def __enter__(self):
            speech = np.full((4800, 2), .2, dtype=np.float32)
            self.callback(speech, 4800, None, None)
            self.callback(np.zeros((96000, 2), dtype=np.float32), 96000, None, "reconnect_gap")
            self.callback(speech, 4800, None, None)
            self.callback(np.zeros((4800, 2), dtype=np.float32), 4800, None, None)
            return self

        def close(self):
            pass

        def __exit__(self, *_args):
            pass

    monkeypatch.setattr(engine, "NativeInputStream", Native)
    monkeypatch.setattr(engine, "settings", replace(
        engine.settings, audio=replace(engine.settings.audio, capture_backend="native"),
    ))
    model = SimpleNamespace(transcribe=lambda *_args, **_kwargs: ([SimpleNamespace(text="speech")], None))
    monkeypatch.setattr(engine.RealtimeTranscriber, "_load_model", lambda _: model)
    cfg = replace(engine.settings.whisper, auto_stop_silence_sec=.2,
                  silence_duration=.05, min_speech_duration=.01)
    transcriber = engine.RealtimeTranscriber(build_capture_plan(AudioSourceMode.BOTH), cfg=cfg)
    transcriber.on_segment = lambda _: transcriber.stop() if len(transcriber.result.segments) == 2 else None
    result = transcriber.start()
    assert len(result.segments) == 2
    assert abs(result.duration_seconds - 2.3) < .001
    assert not transcriber._auto_stopped
