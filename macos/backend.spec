"""A properly structured nested app keeps macOS signing/resource rules intact."""
from pathlib import Path
from PyInstaller.utils.hooks import collect_all

repo = Path(SPECPATH).parent
datas, binaries, hiddenimports = [], [], []
for module in ("faster_whisper", "ctranslate2", "tokenizers", "onnxruntime", "av"):
    data, binary, hidden = collect_all(module)
    datas += data
    binaries += binary
    hiddenimports += hidden
a = Analysis([str(repo / "macos/worker.py")], pathex=[str(repo)],
             datas=datas, binaries=binaries, hiddenimports=hiddenimports,
             excludes=["tkinter", "IPython", "pytest"])
pyz = PYZ(a.pure)
exe = EXE(pyz, a.scripts, [], exclude_binaries=True, name="lecturer-worker",
          console=True, codesign_identity=None)
collection = COLLECT(exe, a.binaries, a.datas, name="lecturer-worker")
app = BUNDLE(collection, name="LecturerWorker.app",
             bundle_identifier="com.lecturer.worker.dev",
             info_plist={"LSUIElement": True,
                         "NSMicrophoneUsageDescription": "Lecturer records microphone audio for transcription."})
