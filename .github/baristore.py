"""Build separate BariStore feeds for the two LC variants sharing one bundle ID."""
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

for side in (False, True):
    name = "LiveContainer + SideStore" if side else "LiveContainer"
    ipa = packages / ("LiveContainer+SideStore.ipa" if side else "LiveContainer.ipa")
    with zipfile.ZipFile(ipa) as archive:
        info = plistlib.loads(archive.read("Payload/LiveContainer.app/Info.plist"))
        embedded = "Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore"
        if (embedded in archive.namelist()) != side or archive.testzip() is not None:
            raise ValueError(f"Wrong variant or corrupt package: {ipa}")

    asset = packages / ("BariStore-LC-SideStore.ipa" if side else "BariStore-LC.ipa")
    ipa.rename(asset)
    source = {
        "name": f"MyLullaby · {name} Nightly",
        "identifier": "io.github.mylullaby.lc" + (".sidestore" if side else ""),
        "iconURL": icon,
        "website": f"https://github.com/{repo}",
        "apps": [{
            "name": name,
            "bundleIdentifier": info["CFBundleIdentifier"],
            "developerName": "MyLullaby",
            "localizedDescription": f"{name} · MyLullaby main",
            "iconURL": icon,
            "versions": [{
                "version": f"{info['CFBundleShortVersionString']}.{build}",
                "date": os.environ["BUILD_DATE"],
                "downloadURL": f"{base}/{asset.name}?build={build}",
                "size": asset.stat().st_size,
                "sha256": hashlib.sha256(asset.read_bytes()).hexdigest(),
                "minOSVersion": info["MinimumOSVersion"],
                "localizedDescription": f"main · {sha[:7]}",
            }],
        }]
    }
    if not side:
        for clone in ("LiveContainer2", "LiveContainer3"):
            clone_ipa = packages / f"{clone}.ipa"
            if not clone_ipa.is_file() or clone_ipa.stat().st_size == 0:
                raise FileNotFoundError(f"missing generated package: {clone_ipa}")
            with zipfile.ZipFile(clone_ipa) as archive:
                clone_info = plistlib.loads(archive.read("Payload/LiveContainer.app/Info.plist"))
            clone_asset = packages / f"BariStore-{clone}.ipa"
            clone_ipa.rename(clone_asset)
            source["apps"].append({"name": clone, "bundleIdentifier": clone_info["CFBundleIdentifier"], "developerName": "MyLullaby", "iconURL": icon, "versions": [{"version": f"{clone_info['CFBundleShortVersionString']}.{build}", "date": os.environ["BUILD_DATE"], "downloadURL": f"{base}/{clone_asset.name}?build={build}", "size": clone_asset.stat().st_size, "sha256": hashlib.sha256(clone_asset.read_bytes()).hexdigest(), "minOSVersion": clone_info["MinimumOSVersion"]}]})
    feed = packages / ("apps_sidestore.json" if side else "apps.json")
    feed.write_text(json.dumps(source, ensure_ascii=False, indent=2) + "\n")
