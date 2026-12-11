import plistlib
import xml.etree.ElementTree as ET

import pytest

from macos.release_update import SPARKLE, make_feed, validate_bundle


def test_feed_contains_signed_archive_and_increasing_build(tmp_path):
    config = {"version": "0.7.0", "build": "10"}
    feed = tmp_path / "appcast.xml"
    feed.write_bytes(make_feed(config, "https://example.com/app.zip", "signature", 123))
    item = ET.parse(feed).find("channel/item")
    assert item.findtext(f"{{{SPARKLE}}}version") == "10"
    assert item.find("enclosure").attrib == {
        "url": "https://example.com/app.zip", "length": "123",
        "type": "application/octet-stream", f"{{{SPARKLE}}}edSignature": "signature",
    }
    with pytest.raises(ValueError, match="increase"):
        make_feed(config, "url", "sig", 1, feed)
    config.update(version="0.7.1", build="11")
    updated = ET.fromstring(make_feed(config, "url", "sig", 2, feed))
    assert [i.findtext(f"{{{SPARKLE}}}version") for i in updated.findall("channel/item")] == ["11", "10"]


def test_wrong_or_local_bundle_cannot_be_published(tmp_path):
    contents = tmp_path / "Contents"
    contents.mkdir()
    config = {"version": "0.7.0", "build": "10", "public_key": "pub", "feed": "url"}
    info = {
        "CFBundleIdentifier": "com.lecturer.menubar.dev",
        "CFBundleShortVersionString": "0.7.0", "CFBundleVersion": "10",
        "SUPublicEDKey": "wrong", "SUFeedURL": "url",
    }
    path = contents / "Info.plist"
    path.write_bytes(plistlib.dumps(info))
    with pytest.raises(ValueError, match="metadata"):
        validate_bundle(tmp_path, config)
    info.update(SUPublicEDKey="pub", LecturerRepository="/checkout")
    path.write_bytes(plistlib.dumps(info))
    with pytest.raises(ValueError, match="Local"):
        validate_bundle(tmp_path, config)
