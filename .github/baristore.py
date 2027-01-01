"""Build the BariStore feed for the standalone LiveContainer package."""
import hashlib
import json
import os
import plistlib
import zipfile
from datetime import datetime, timezone
from pathlib import Path

repo = os.environ["GITHUB_REPOSITORY"]
sha = os.environ["BUILD_SHA"]
# BariStore compares version components numerically. Use the same UTC suffix for local and CI builds.
build_date = datetime.fromisoformat(os.environ["BUILD_DATE"].replace("Z", "+00:00"))
if build_date.tzinfo is None:
    raise ValueError("BUILD_DATE must include a time zone")
build_date = build_date.astimezone(timezone.utc)
build = build_date.strftime("%Y%m%d%H%M%S")
base = f"https://github.com/{repo}/releases/download/nightly"
icon = f"https://raw.githubusercontent.com/{repo}/{sha}/screenshots/AppIcon1024.png"
packages = Path("packages")
ipa = packages / "LiveContainer.ipa"
if not ipa.is_file() or ipa.stat().st_size == 0:
    raise FileNotFoundError(f"missing generated package: {ipa}")

with zipfile.ZipFile(ipa) as archive:
    info = plistlib.loads(archive.read("Payload/LiveContainer.app/Info.plist"))
    if archive.testzip() is not None:
        raise ValueError(f"corrupt package: {ipa}")

# Cached feeds must keep pointing at the original bytes after later releases.
hasher = hashlib.sha256()
with ipa.open("rb") as stream:
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        hasher.update(chunk)
digest = hasher.hexdigest()
asset = packages / f"BariStore-LC-{digest}.ipa"
ipa.rename(asset)
base_version = {
    "version": f"{info['CFBundleShortVersionString']}.{build}",
    "date": build_date.isoformat().replace("+00:00", "Z"),
    "downloadURL": f"{base}/{asset.name}",
    "size": asset.stat().st_size,
    "sha256": digest,
    "minOSVersion": info["MinimumOSVersion"],
    "localizedDescription": f"main · {sha[:7]}",
}
source = {
    "name": "MyLullaby · LiveContainer Nightly",
    "identifier": "io.github.mylullaby.lc",
    "iconURL": icon,
    "website": f"https://github.com/{repo}",
    "apps": [{
        "name": "LiveContainer",
        "bundleIdentifier": info["CFBundleIdentifier"],
        "developerName": "MyLullaby",
        "localizedDescription": "LiveContainer · MyLullaby main",
        "iconURL": icon,
        "versions": [base_version],
    }],
}
for clone in ("LiveContainer2", "LiveContainer3"):
    source["apps"].append({
        "name": clone,
        "bundleIdentifier": f"com.kdt.{clone}",
        "developerName": "MyLullaby",
        "iconURL": icon,
        "baristore": {"key": f"com.kdt.{clone}|LiveContainer.ipa", "copy": clone},
        "versions": [dict(base_version, baristore={"copy": clone})],
    })

(packages / "apps.json").write_text(json.dumps(source, ensure_ascii=False, indent=2) + "\n")
