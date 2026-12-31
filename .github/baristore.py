"""Build the BariStore feed for the standalone LiveContainer package."""
import hashlib
import json
import os
import plistlib
import zipfile
from pathlib import Path

repo = os.environ["GITHUB_REPOSITORY"]
sha = os.environ["BUILD_SHA"]
build = os.environ["BUILD_VERSION"]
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

asset = packages / "BariStore-LC.ipa"
ipa.rename(asset)
base_version = {
    "version": f"{info['CFBundleShortVersionString']}.{build}",
    "date": os.environ["BUILD_DATE"],
    "downloadURL": f"{base}/{asset.name}?build={build}",
    "size": asset.stat().st_size,
    "sha256": hashlib.sha256(asset.read_bytes()).hexdigest(),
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
