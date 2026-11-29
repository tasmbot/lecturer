"""Entry point for the bundled Python backend (no checkout required)."""
import multiprocessing

# Frozen child processes (including resource_tracker) must be dispatched before
# importing argparse/the pipeline; otherwise they accidentally enter the CLI.
if __name__ == "__main__":
    multiprocessing.freeze_support()

from lecturer.cli import main

if __name__ == "__main__":
    import sys

    if "--runtime-check" in sys.argv or "--model-check" in sys.argv:
        # Exercise native modules without capturing audio or downloading models.
        import json
        import av
        import ctranslate2
        import onnxruntime
        import sounddevice
        from lecturer.config import settings

        result = {
            "frozen": bool(getattr(sys, "frozen", False)),
            "av": av.__version__,
            "ctranslate2": ctranslate2.__version__,
            "onnxruntime": onnxruntime.__version__,
            "portaudio": sounddevice.get_portaudio_version()[1],
            "save_source_audio": settings.audio.save_source_audio,
        }
        if "--model-check" in sys.argv:
            from pathlib import Path
            import numpy as np
            from faster_whisper import WhisperModel

            model_path = Path(settings.whisper.model_path).expanduser()
            if not model_path.is_dir():
                raise FileNotFoundError("Local Whisper model not found")
            model = WhisperModel(str(model_path), device="cpu", compute_type="int8", local_files_only=True)
            segments, _ = model.transcribe(np.zeros(16000, dtype=np.float32), language="ru", vad_filter=True)
            list(segments)
            result["local_model_and_vad"] = "ok"
        print(json.dumps(result))
    else:
        raise SystemExit(main())
