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
