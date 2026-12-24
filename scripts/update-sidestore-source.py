#!/usr/bin/env python3
"""Publish a PocketChat iPad release into the SideStore / AltStore source."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import plistlib
import re
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "PocketChat-iPad/PocketChatIPad"
REPO = "Ararataki-number-one/yuanying-chat-ipad"
RAW = f"https://raw.githubusercontent.com/{REPO}/main"
ICON = f"{RAW}/PocketChat-iPad/PocketChatIPad/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
BUNDLE_ID = "app.pocketchat.PocketChatIPad"
DATE_FORMAT = "%Y-%m-%dT%H:%M:%SZ"
LEGACY_FIELDS = {"date": "versionDate", "localizedDescription": "versionDescription"}
FIELDS = ("version", "buildVersion", "date", "localizedDescription", "downloadURL",
          "size", "sha256", "minOSVersion")


def load_source(path):
    source = {
        "name": "PocketChat iPad",
        "identifier": "app.pocketchat.ipad.source",
        "sourceURL": f"{RAW}/apps.json",
        "website": f"https://github.com/{REPO}",
        "iconURL": ICON,
        "apps": [{"bundleIdentifier": BUNDLE_ID, "versions": []}],
        "news": [],
    }
    if path.exists():
        existing = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(existing, dict) or not isinstance(existing.get("apps"), list) or not existing["apps"]:
            raise ValueError("Expected a nonempty apps array")
        source.update(existing)
    app = source["apps"][0]
    if not isinstance(app, dict) or app.get("bundleIdentifier") != BUNDLE_ID:
        raise ValueError("Unexpected apps[0].bundleIdentifier")
    app.setdefault("name", "PocketChat iPad")
    app.setdefault("developerName", "PocketChat")
    app.setdefault("localizedDescription", "原生 iPad 多环境浏览器，支持独立网站数据、代理配置和加密环境迁移。")
    app.setdefault("iconURL", ICON)
    for obj, fields in ((source, ("name", "identifier", "sourceURL")),
                        (app, ("name", "developerName", "localizedDescription", "iconURL"))):
        for key in fields:
            if not isinstance(obj[key], str) or not obj[key].strip():
                raise ValueError(f"Expected nonempty text for {key}")
    if source["sourceURL"] != f"{RAW}/apps.json":
        raise ValueError("Unexpected source URL")
    info = plistlib.loads((APP / "Info.plist").read_bytes())
    app["appPermissions"] = {
        "entitlements": sorted(plistlib.loads((APP / "PocketChatIPad.entitlements").read_bytes())),
        "privacy": {key: value for key, value in info.items()
                    if key.startswith("NS") and key.endswith("UsageDescription")},
    }
    if "version" in app and ("versions" not in app or app["versions"] == []):
        app["versions"] = [{key: app[LEGACY_FIELDS.get(key, key)] for key in FIELDS
                            if LEGACY_FIELDS.get(key, key) in app}]
    if not isinstance(app.get("versions"), list):
        raise ValueError("Expected an app versions array")
    return source


def validate(release):
    if not isinstance(release, dict):
        raise ValueError("Expected a version object")
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){2}", release.get("version", "")):
        raise ValueError("Expected a version in x.y.z format")
    if not re.fullmatch(r"[0-9]+", release.get("buildVersion", "0")):
        raise ValueError("Invalid buildVersion")
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", release.get("minOSVersion", "17.0")):
        raise ValueError("Invalid minOSVersion")
    date = release.get("date")
    if not isinstance(date, str):
        raise ValueError("Missing release date")
    datetime.fromisoformat(date.replace("Z", "+00:00"))
    if not isinstance(release.get("localizedDescription", ""), str):
        raise ValueError("Expected text for localizedDescription")
    if type(release.get("size")) is not int or release["size"] <= 0:
        raise ValueError("Expected positive IPA size in bytes")
    if "sha256" in release and not re.fullmatch(r"[a-fA-F0-9]{64}", release["sha256"]):
        raise ValueError("Invalid SHA-256 digest")
    url = urlsplit(release.get("downloadURL", ""))
    if (url.scheme != "https" or not url.path or
            url.netloc.lower() not in {"github.com", "raw.githubusercontent.com", "objects.githubusercontent.com"}):
        raise ValueError("Expected a trusted HTTPS download URL")


def update(args):
    source = load_source(args.output)
    app = source["apps"][0]
    versions = {}
    for entry in app["versions"]:
        if isinstance(entry, dict) and type(entry.get("buildVersion")) is int:
            entry["buildVersion"] = str(entry["buildVersion"])
        validate(entry)
        versions.setdefault((entry["version"], entry.get("buildVersion")), entry)

    # A rebuild replaces the same version/build without changing its publication date.
    key = (args.version, args.build_version)
    previous = versions.get(key, {})
    notes = args.notes_file.read_text(encoding="utf-8") if args.notes_file else args.notes
    release = {
        **previous,
        "version": args.version,
        "buildVersion": args.build_version,
        "date": args.date or previous.get("date") or datetime.now(timezone.utc).strftime(DATE_FORMAT),
        "localizedDescription": notes.strip(),
        "downloadURL": args.download_url,
        "size": args.size,
        "sha256": args.sha256.lower(),
        "minOSVersion": args.min_os_version,
    }
    validate(release)
    versions[key] = release
    app["versions"] = sorted(versions.values(), reverse=True, key=lambda v: (
        tuple(map(int, v["version"].split("."))), int(v.get("buildVersion", 0))))
    latest = app["versions"][0]
    for field in FIELDS:
        legacy_key = LEGACY_FIELDS.get(field, field)
        if field in latest:
            app[legacy_key] = latest[field]
        else:
            app.pop(legacy_key, None)

    data = json.dumps(source, ensure_ascii=False, indent=2, allow_nan=False) + "\n"
    args.output.write_bytes(data.encode("utf-8"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "apps.json")
    parser.add_argument("--version", required=True)
    parser.add_argument("--build-version", required=True)
    parser.add_argument("--date", help="Release date in UTC (YYYY-MM-DDTHH:MM:SSZ)")
    parser.add_argument("--min-os-version", default="17.0")
    parser.add_argument("--download-url", required=True)
    parser.add_argument("--size", type=int, required=True)
    parser.add_argument("--sha256", required=True)
    notes_group = parser.add_mutually_exclusive_group(required=True)
    notes_group.add_argument("--notes")
    notes_group.add_argument("--notes-file", type=Path)
    try:
        update(parser.parse_args())
    except (OSError, ValueError, TypeError) as error:
        parser.error(str(error))
