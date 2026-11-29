"""The app must receive JSON only, even when a model prints streamed text."""
import json
from types import SimpleNamespace

from lecturer import cli


def test_json_events_keep_model_output_off_protocol(monkeypatch, capsys):
    def run(args, emit):
        print("model tokens that are not JSON")
        emit(event="state", state="recording")
        emit(event="completed", summary_path="/tmp/summary.md")
        return 0

    monkeypatch.setattr(cli, "_start_pipeline", run)
    assert cli.cmd_start(SimpleNamespace(events_json=True)) == 0
    captured = capsys.readouterr()
    events = [json.loads(line) for line in captured.out.splitlines()]
    assert [event["event"] for event in events] == ["state", "completed"]
    assert "model tokens" in captured.err


def test_worker_error_is_reported_as_event(monkeypatch, capsys):
    def fail(args, emit):
        raise ValueError("missing device")

    monkeypatch.setattr(cli, "_start_pipeline", fail)
    assert cli.cmd_start(SimpleNamespace(events_json=True)) == 1
    event = json.loads(capsys.readouterr().out)
    assert event == {"event": "error", "message": "missing device"}
