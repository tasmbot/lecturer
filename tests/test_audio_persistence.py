"""Recording continues without a WAV; explicit opt-in passes a WAV path."""
from types import SimpleNamespace
from dataclasses import replace
import os
import subprocess
import sys

import pytest

from lecturer import orchestrator
from lecturer.audio.capture import AudioSourceMode
from lecturer.session import SessionMeta


@pytest.mark.parametrize("value,expected", [("", "False"), ("true", "True")])
def test_explicit_config_defaults_to_no_wav_but_allows_opt_in(tmp_path, value, expected):
    config = tmp_path / ".env"
    config.write_text(f"LECTURER_SAVE_SOURCE_AUDIO={value}\n" if value else "")
    env = dict(os.environ, LECTURER_ENV_FILE=str(config))
    env.pop("LECTURER_SAVE_SOURCE_AUDIO", None)
    result = subprocess.run(
        [sys.executable, "-c", "from lecturer.config import settings; print(settings.audio.save_source_audio)"],
        env=env, check=True, text=True, capture_output=True,
    )
    assert result.stdout.strip() == expected


@pytest.mark.parametrize("save_audio", [False, True])
def test_pipeline_only_supplies_audio_path_when_enabled(monkeypatch, tmp_path, save_audio):
    captured = {}

    class Transcriber:
        _auto_stopped = False
        _stop_event = SimpleNamespace(is_set=lambda: False)

        def __init__(self, **kwargs):
            captured.update(kwargs)

        def start(self):
            self.result = SimpleNamespace(text="speech", duration_seconds=1, segments=[1])
            return self.result

    monkeypatch.setattr(orchestrator, "RealtimeTranscriber", Transcriber)
    monkeypatch.setattr(orchestrator, "settings", replace(
        orchestrator.settings,
        audio=replace(orchestrator.settings.audio, save_source_audio=save_audio),
    ))
    pipeline = orchestrator.Pipeline.__new__(orchestrator.Pipeline)
    pipeline.source_mode = AudioSourceMode.MIC
    pipeline.detected_device = None
    pipeline._stop_requested = False
    pipeline.on_event = lambda **event: None
    pipeline.session = SimpleNamespace(
        audio_path=tmp_path / "audio_sources.wav",
        transcript_path=tmp_path / "transcript.md",
        meta=SessionMeta(source_mode="mic", started_at="test"),
    )
    pipeline._run_transcription()
    assert captured["audio_path"] == (pipeline.session.audio_path if save_audio else None)
    assert pipeline.session.transcript_path.read_text() == "speech"
