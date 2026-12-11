#!/usr/bin/env python3
"""Package/sign a dev update; optionally upload it and stage its appcast.

Private signing material stays in Keychain. GitHub credentials are read from
the existing git helper into memory and never included in a command or log.
"""
import argparse
import json
import platform
import plistlib
import ssl
import subprocess
import tempfile
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
import zipfile
from datetime import datetime, timezone
from email.utils import format_datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
REPO = "tasmbot/lecturer"
ET.register_namespace("sparkle", SPARKLE)


def run(*args):
    result = subprocess.run(args, text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"{Path(args[0]).name} failed: {(result.stdout + result.stderr).strip()}")
    return result.stdout.strip()


def validate_info(info, config):
    expected = {
        "CFBundleIdentifier": "com.lecturer.menubar.dev",
        "CFBundleShortVersionString": config["version"],
        "CFBundleVersion": config["build"],
        "SUPublicEDKey": config["public_key"],
        "SUFeedURL": config["feed"],
    }
    if any(info.get(k) != v for k, v in expected.items()):
        raise ValueError("Bundle metadata differs from update-config.json; rebuild first")
    if "LecturerRepository" in info:
        raise ValueError("Local checkout builds cannot be published")


def validate_bundle(app, config):
    with (app / "Contents/Info.plist").open("rb") as stream:
        validate_info(plistlib.load(stream), config)
    if not (app / "Contents/Helpers/LecturerWorker.app/Contents/MacOS/lecturer-worker").is_file():
        raise ValueError("Bundled Python worker is missing")
    if platform.machine() != "arm64":
        raise ValueError("The dev distribution currently supports arm64 only")


def make_feed(config, url, signature, length, previous=None):
    if previous and previous.exists():
        feed = ET.parse(previous).getroot()
    else:
        feed = ET.Element("rss", {"version": "2.0"})
        channel = ET.SubElement(feed, "channel")
        ET.SubElement(channel, "title").text = "Lecturer dev updates"
        ET.SubElement(channel, "link").text = "https://github.com/" + REPO
        ET.SubElement(channel, "description").text = "Signed macOS arm64 updates"
        ET.SubElement(channel, "language").text = "ru"
    channel = feed.find("channel")
    if channel is None:
        raise ValueError("Invalid appcast: missing channel")
    item = ET.Element("item")
    ET.SubElement(item, "title").text = "Lecturer " + config["version"]
    ET.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, f"{{{SPARKLE}}}version").text = config["build"]
    ET.SubElement(item, f"{{{SPARKLE}}}shortVersionString").text = config["version"]
    ET.SubElement(item, f"{{{SPARKLE}}}minimumSystemVersion").text = "13.0"
    ET.SubElement(item, "description").text = "Обновление Lecturer (канал dev)."
    ET.SubElement(item, "enclosure", {
        "url": url, "length": str(length), "type": "application/octet-stream",
        f"{{{SPARKLE}}}edSignature": signature,
    })
    for old in list(channel.findall("item")):
        old_build = old.findtext(f"{{{SPARKLE}}}version", "0")
        if int(old_build) >= int(config["build"]):
            raise ValueError("Build number must increase for each release")
    channel.insert(0, item)
    for old in channel.findall("item")[10:]:
        channel.remove(old)
    ET.indent(feed)
    return ET.tostring(feed, encoding="utf-8", xml_declaration=True) + b"\n"


class GitHub:
    def __init__(self):
        result = subprocess.run(
            ["git", "credential", "fill"], cwd=ROOT, text=True, capture_output=True,
            input="protocol=https\nhost=github.com\n\n", check=True,
        )
        values = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
        self.token = values.get("password")
        if not self.token:
            raise ValueError("No GitHub credential found in git credential helper")
        # python.org macOS installations may have no default CA bundle until
        # Install Certificates.command is run. Add Apple's PEM roots while
        # retaining certificate/hostname verification and custom default roots.
        self.tls = ssl.create_default_context()
        system_roots = Path("/etc/ssl/cert.pem")
        if system_roots.is_file():
            self.tls.load_verify_locations(cafile=str(system_roots))

    def request(self, url, data=None, method=None, content_type="application/json"):
        request = urllib.request.Request(url, data=data, method=method, headers={
            "Authorization": "Bearer " + self.token,
            "Accept": "application/vnd.github+json",
            "Content-Type": content_type,
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "Lecturer-release",
        })
        try:
            with urllib.request.urlopen(request, timeout=300, context=self.tls) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            # Never include request headers or credential helper output.
            raise RuntimeError(f"GitHub API returned HTTP {error.code}") from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=ROOT / "dist/Lecturer.app")
    parser.add_argument("--publish", action="store_true", help="Upload GitHub prerelease and stage appcast.xml")
    args = parser.parse_args()
    config = json.loads((ROOT / "macos/update-config.json").read_text())
    validate_bundle(args.app, config)
    run("codesign", "--verify", "--deep", "--strict", str(args.app))
    tools = Path(run("bash", str(ROOT / "macos/fetch-sparkle.sh")))
    folder = ROOT / "dist" / ("release-" + config["version"])
    folder.mkdir(parents=True, exist_ok=True)
    archive = folder / ("Lecturer-" + config["version"] + "-arm64.zip")
    if args.publish:
        # Publish exactly the reviewed artifact; do not repackage/re-sign it.
        prepared = ET.parse(folder / "appcast.xml").find("channel/item/enclosure")
        if prepared is None:
            raise ValueError("Prepare the signed release first")
        signature = prepared.attrib[f"{{{SPARKLE}}}edSignature"]
    else:
        public_key = run(str(tools / "bin/generate_keys"), "--account", config["keychain_account"], "-p")
        if public_key != config["public_key"]:
            raise ValueError("Keychain public key does not match the key trusted by the application")
        # Always prepare the current bundle, never reuse an older unsigned build.
        with tempfile.TemporaryDirectory(dir=folder) as staging:
            fresh = Path(staging) / archive.name
            run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(args.app), str(fresh))
            fresh.replace(archive)
        signature = run(str(tools / "bin/sign_update"), "--account", config["keychain_account"], "-p", str(archive))
    # Verify against the key the installed app trusts, without asking Keychain
    # for private-key access a second time just to verify a public signature.
    verifier = tools / "verify-lecturer-update"
    run("swiftc", str(ROOT / "macos/VerifyUpdate.swift"), "-o", str(verifier))
    run(str(verifier), str(archive), config["public_key"], signature)
    with zipfile.ZipFile(archive) as packaged:
        validate_info(plistlib.loads(packaged.read("Lecturer.app/Contents/Info.plist")), config)
    tag = "dev-v" + config["version"]
    url = f"https://github.com/{REPO}/releases/download/{tag}/{archive.name}"
    feed = make_feed(config, url, signature, archive.stat().st_size, ROOT / "appcast.xml")
    (folder / "appcast.xml").write_bytes(feed)
    print("Signed and verified:", archive)
    if not args.publish:
        print("Prepared feed:", folder / "appcast.xml")
        return
    if run("git", "-C", str(ROOT), "branch", "--show-current") != "dev":
        raise ValueError("Publish updates only from dev")
    if run("git", "-C", str(ROOT), "status", "--porcelain"):
        raise ValueError("Commit implementation before publishing")
    # Confirm the target commit already exists on GitHub before creating a tag.
    commit = run("git", "-C", str(ROOT), "rev-parse", "HEAD")
    remote = run("git", "-C", str(ROOT), "ls-remote", "origin", "refs/heads/dev").split()[0]
    if remote != commit:
        raise ValueError("Push dev before publishing")
    github = GitHub()
    api = f"https://api.github.com/repos/{REPO}/releases"
    release = github.request(api, json.dumps({
        "tag_name": tag, "target_commitish": commit,
        "name": "Lecturer " + config["version"] + " (dev)",
        "body": "Подписанная автономная сборка macOS arm64. Автообновление через Sparkle; см. README.",
        "draft": True, "prerelease": True,
    }).encode(), "POST")
    upload = release["upload_url"].split("{")[0] + "?name=" + archive.name
    asset = github.request(upload, archive.read_bytes(), "POST", "application/zip")
    if asset.get("size") != archive.stat().st_size:
        raise ValueError("Uploaded archive size mismatch; release left as draft")
    # A feed never points to a missing/unpublished asset.
    published = github.request(api + "/" + str(release["id"]), b'{"draft":false}', "PATCH")
    temporary = ROOT / "appcast.xml.tmp"
    temporary.write_bytes(feed)
    temporary.replace(ROOT / "appcast.xml")
    print("Published:", published["html_url"])
    print("Commit and push appcast.xml to make the update visible to installed apps.")


if __name__ == "__main__":
    main()
