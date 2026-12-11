#!/usr/bin/env python3
"""Exercise a signed Sparkle download, bundle replacement and relaunch in /tmp."""
import functools
import http.server
import json
import plistlib
import shutil
import subprocess
import tempfile
import threading
import time
import uuid
from pathlib import Path

from release_update import ROOT, make_feed, run


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


def main():
    tools = Path(run("bash", str(ROOT / "macos/fetch-sparkle.sh")))
    config = json.loads((ROOT / "macos/update-config.json").read_text())
    with tempfile.TemporaryDirectory(prefix="lecturer-update-test-") as directory:
        folder = Path(directory)
        server = http.server.ThreadingHTTPServer(
            ("127.0.0.1", 0), functools.partial(QuietHandler, directory=folder),
        )
        threading.Thread(target=server.serve_forever, daemon=True).start()
        address = f"http://127.0.0.1:{server.server_port}"
        try:
            bundle_id = "com.lecturer.updater-test." + uuid.uuid4().hex
            binary = folder / "test"
            run("clang", "-fobjc-arc", str(ROOT / "macos/UpdaterIntegration.m"),
                "-F", str(tools), "-framework", "Sparkle", "-framework", "AppKit",
                "-Wl,-rpath,@executable_path/../Frameworks", "-o", str(binary))
            for build, parent in [("1", folder / "installed"), ("2", folder / "payload")]:
                app = parent / "LecturerUpdateTest.app"
                contents = app / "Contents"
                (contents / "MacOS").mkdir(parents=True)
                (contents / "Frameworks").mkdir()
                shutil.copy2(binary, contents / "MacOS/Test")
                run("ditto", str(tools / "Sparkle.framework"), str(contents / "Frameworks/Sparkle.framework"))
                (contents / "Info.plist").write_bytes(plistlib.dumps({
                    "CFBundleIdentifier": bundle_id, "CFBundleName": "LecturerUpdateTest",
                    "CFBundleExecutable": "Test", "CFBundlePackageType": "APPL",
                    "CFBundleVersion": build, "CFBundleShortVersionString": build,
                    "LSUIElement": True, "SUFeedURL": address + "/appcast.xml",
                    "SUPublicEDKey": config["public_key"], "SUEnableAutomaticChecks": False,
                    "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
                }))
                run("codesign", "--force", "--sign", "-", str(app))
            archive = folder / "update.zip"
            run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent",
                str(folder / "payload/LecturerUpdateTest.app"), str(archive))
            signature = run(str(tools / "bin/sign_update"), "--account",
                            config["keychain_account"], "-p", str(archive))
            (folder / "appcast.xml").write_bytes(make_feed(
                {"version": "2", "build": "2"}, address + "/update.zip",
                signature, archive.stat().st_size,
            ))
            app = folder / "installed/LecturerUpdateTest.app"
            result = app.parent / "result.txt"
            with (folder / "output.log").open("w") as log:
                process = subprocess.Popen([str(app / "Contents/MacOS/Test")], stdout=log, stderr=log)
                deadline = time.monotonic() + 90
                try:
                    while not result.exists() and time.monotonic() < deadline:
                        time.sleep(0.25)
                    if not result.exists():
                        raise RuntimeError("Sparkle timed out: " + (folder / "output.log").read_text())
                    message = result.read_text()
                    if message != "updated:2":
                        raise RuntimeError(message)
                    process.wait(timeout=10)
                    with (app / "Contents/Info.plist").open("rb") as stream:
                        assert plistlib.load(stream)["CFBundleVersion"] == "2"
                    print("Sparkle integration: signed download, replacement and relaunch passed")
                finally:
                    if process.poll() is None:
                        process.terminate()
                        process.wait(timeout=10)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    main()
