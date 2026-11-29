"""Check PCM framing/cleanup without hardware or new macOS permissions."""
import queue
import sys

import numpy as np
import pytest

from lecturer.audio.native import NativeInputStream


def helper(tmp_path, body):
    script = tmp_path / "capture"
    script.write_text(f"#!{sys.executable}\n" + body)
    script.chmod(0o700)
    return str(script)


def test_native_pcm_header_and_separate_channels(tmp_path):
    path = helper(tmp_path, """import sys, struct, time
sys.stdout.buffer.write(b'{"sample_rate":48000,"channels":2}\\n')
sys.stdout.buffer.write(struct.pack('<ffff', 0.25, 0.5, -0.25, -0.5))
sys.stdout.buffer.flush()
time.sleep(5)
""")
    stream = NativeInputStream("both", "default", path)
    assert stream.prepare() == 48000
    received = queue.Queue()
    stream.callback = lambda frames, *_: received.put(frames.copy())
    stream.blocksize = 2
    with stream:
        np.testing.assert_allclose(received.get(timeout=3), [[0.25, 0.5], [-0.25, -0.5]])
    assert stream.process.poll() is not None


def test_native_start_failure_surfaces_permission_message(tmp_path):
    path = helper(tmp_path, "import sys\nsys.stderr.write('Permission denied')\nsys.exit(1)\n")
    stream = NativeInputStream("both", "default", path)
    with pytest.raises(RuntimeError, match="Permission denied"):
        stream.prepare()
    assert stream.process.poll() is not None


def test_route_change_restarts_at_new_rate_and_preserves_session_rate(tmp_path):
    counter = tmp_path / "starts"
    path = helper(tmp_path, f"""import sys, struct, time
from pathlib import Path
counter = Path({str(counter)!r})
first = not counter.exists()
counter.write_text('started')
rate = 48000 if first else 44100
sys.stdout.buffer.write(('{{"sample_rate":%d,"channels":2}}\\n' % rate).encode())
count = rate // 10
sys.stdout.buffer.write(struct.pack('<ff', 0.25 if first else 0.75, 0.5) * count)
sys.stdout.buffer.flush()
if first:
    time.sleep(.15)
    sys.exit(75)
time.sleep(10)
""")
    events = queue.Queue()
    stream = NativeInputStream("both", "default", path, on_state=events.put)
    assert stream.prepare() == 48000
    received = queue.Queue()
    stream.callback = lambda frames, _n, _t, status: received.put((frames.copy(), status))
    stream.blocksize = 4800
    with stream:
        initial, status = received.get(timeout=3)
        assert initial.shape == (4800, 2) and status is None
        assert events.get(timeout=3) == "reconnecting"
        gaps = []
        while True:
            frames, status = received.get(timeout=3)
            if status == "reconnect_gap":
                gaps.append(frames)
            else:
                break
        assert frames.shape == (4800, 2)  # 44.1 kHz was resampled to 48 kHz
        np.testing.assert_allclose(frames[:, 0], .75)
        assert gaps and all(not block.any() for block in gaps)
        assert events.get(timeout=3) == "recording"
    assert stream.reconnect_count == 1
    assert stream.gap_seconds > 0
    assert stream.error is None


def test_stop_during_reconnect_does_not_spawn_another_worker(tmp_path):
    path = helper(tmp_path, "import sys,time\nsys.stdout.buffer.write(b'{\"sample_rate\":48000,\"channels\":2}\\n');sys.stdout.buffer.flush()\ntime.sleep(.05)\nsys.exit(75)\n")
    events = queue.Queue()
    stream = NativeInputStream("both", "default", path, on_state=events.put)
    stream.prepare()
    stream.blocksize = 4800
    stream.callback = lambda *_: None
    with stream:
        assert events.get(timeout=3) == "reconnecting"
        stream.close()
    assert stream.error is None
    assert not stream.thread.is_alive()


def test_route_marker_recovers_even_if_old_helper_cleanup_hangs(tmp_path):
    counter = tmp_path / "starts"
    path = helper(tmp_path, f"""import sys,struct,time,signal
from pathlib import Path
counter=Path({str(counter)!r})
first=not counter.exists()
counter.write_text('started')
if first:signal.signal(signal.SIGTERM,signal.SIG_IGN)
sys.stdout.buffer.write(b'{{"sample_rate":48000,"channels":2}}\\n')
sys.stdout.buffer.write(struct.pack('<ff', .25 if first else .75, .5)*4800)
sys.stdout.buffer.flush()
if first:
    time.sleep(.15)
    sys.stderr.write('LECTURER_RECONNECT output changed\\n')
    sys.stderr.flush()
time.sleep(10)
""")
    stream = NativeInputStream("both", "default", path)
    stream.prepare()
    stream.blocksize = 4800
    received = queue.Queue()
    stream.callback = lambda x, _n, _t, status: received.put((x.copy(), status))
    with stream:
        old_process = stream.process
        received.get(timeout=3)
        while True:
            frames, status = received.get(timeout=5)
            if status is None:
                break
        np.testing.assert_allclose(frames[:, 0], .75)
        assert old_process.poll() is not None
    assert stream.error is None
