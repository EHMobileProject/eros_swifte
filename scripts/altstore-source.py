#!/usr/bin/env python3
"""Add a notarized release to the AltStore PAL source.

Usage:
  python3 -I scripts/altstore-source.py --adp <ADP folder> --source <source.json> \
      --base-url <release download URL> --marketplace-id <Apple ID> [--notes <text>]

<ADP folder> is the alternative distribution package as AltStore delivers it (unzipped): manifest.json, signature and
one .ipa per variant, at any depth. Its files are hosted unchanged as GitHub Release assets, so the version lists every
file in assetURLs (key: file name without extension), as AltStore documents for hosts that cannot keep the ADP's
folders: https://faq.altstore.io/developers/make-a-source

--source is read if it exists (a new one is started otherwise) and written back with the new version first: AltStore
treats versions[0] as the latest. The app's appPermissions are taken from the package itself (entitlements of every
variant, the Info.plist usage descriptions), because AltStore refuses to install when they differ.

Prints the files to upload to the release, one path per line. Exit codes: 0 written, 64 bad usage, 1 the package or
source is not usable.
"""

import argparse
import datetime
import json
import os
import plistlib
import subprocess
import sys
import tempfile
import zipfile

BUNDLE_ID = "proj.eros.swifte"
REPOSITORY = "https://github.com/EHMobileProject/eros_swifte"
ICON = "https://raw.githubusercontent.com/EHMobileProject/eros_swifte/main/.github/assets/app-icon.png"
TINT = "#8E1B3E"
DESCRIPTION = (
    "A native SwiftUI client for E-Hentai and ExHentai on iPhone and iPad. SE stands for Swift Edition: "
    "a ground-up rewrite of the Flutter app Eros-FE."
)
# Not listed in appPermissions (AltStore adds them itself).
IMPLICIT_ENTITLEMENTS = {"application-identifier", "com.apple.developer.team-identifier"}


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def new_source(marketplace_id):
    return {
        "name": "Eros-SE",
        "subtitle": "Swift Edition of Eros",
        "description": DESCRIPTION,
        "iconURL": ICON,
        "website": REPOSITORY,
        "tintColor": TINT,
        "nsfw": True,
        "apps": [
            {
                "name": "Eros-SE",
                "bundleIdentifier": BUNDLE_ID,
                "marketplaceID": marketplace_id,
                "developerName": "EHMobileProject",
                "subtitle": "E-Hentai client, Swift Edition",
                "localizedDescription": DESCRIPTION,
                "iconURL": ICON,
                "tintColor": TINT,
                "category": "entertainment",
                "versions": [],
                "appPermissions": {"entitlements": [], "privacy": {}},
            }
        ],
        "news": [],
    }


def package_files(adp):
    files = {}
    for folder, _, names in os.walk(adp):
        for name in names:
            if name.startswith("."):
                continue
            path = os.path.join(folder, name)
            key = os.path.splitext(name)[0]
            if key in files:
                fail(f"two files would share the asset name {key}: {files[key]} and {path}")
            files[key] = path
    if "manifest" not in files or "signature" not in files:
        fail(f"no manifest.json or signature in {adp}")
    variants = sorted(path for path in files.values() if path.endswith(".ipa"))
    if not variants:
        fail(f"no .ipa variant in {adp}")
    return files, variants


def app_info(ipa):
    """Info.plist and entitlements of the app in one variant."""
    with tempfile.TemporaryDirectory() as scratch, zipfile.ZipFile(ipa) as archive:
        apps = {name.split("/")[1] for name in archive.namelist() if name.startswith("Payload/") and ".app/" in name}
        if len(apps) != 1:
            fail(f"{ipa} does not hold exactly one app: {sorted(apps)}")
        archive.extractall(scratch)
        app = os.path.join(scratch, "Payload", apps.pop())
        with open(os.path.join(app, "Info.plist"), "rb") as handle:
            info = plistlib.load(handle)
        signed = subprocess.run(
            ["codesign", "-d", "--entitlements", "-", "--xml", app], capture_output=True, check=False
        )
        if signed.returncode != 0:
            fail(f"codesign could not read the entitlements of {ipa}: {signed.stderr.decode(errors='replace')}")
        entitlements = plistlib.loads(signed.stdout) if signed.stdout.strip() else {}
    return info, entitlements


def main():
    parser = argparse.ArgumentParser(description="Add a notarized release to the AltStore PAL source.")
    parser.add_argument("--adp", required=True)
    parser.add_argument("--source", required=True)
    parser.add_argument("--base-url", required=True, help="e.g. .../releases/download/v0.1.0")
    parser.add_argument("--marketplace-id", required=True, help="the app's Apple ID in App Store Connect")
    parser.add_argument("--notes", default="")
    try:
        args = parser.parse_args()
    except SystemExit as error:
        sys.exit(0 if error.code == 0 else 64)

    files, variants = package_files(args.adp)
    infos = [app_info(ipa) for ipa in variants]
    info = infos[0][0]
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        fail(f"the package is {info.get('CFBundleIdentifier')}, not {BUNDLE_ID}")
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    for other, _ in infos[1:]:
        if (other["CFBundleShortVersionString"], other["CFBundleVersion"]) != (version, build):
            fail("the variants are not the same version")
    entitlements = sorted({key for _, granted in infos for key in granted} - IMPLICIT_ENTITLEMENTS)
    privacy = {key: value for key, value in sorted(info.items()) if key.endswith("UsageDescription")}

    if os.path.exists(args.source):
        with open(args.source, encoding="utf-8") as handle:
            source = json.load(handle)
    else:
        source = new_source(args.marketplace_id)
    apps = [app for app in source["apps"] if app["bundleIdentifier"] == BUNDLE_ID]
    if len(apps) != 1:
        fail(f"{args.source} does not list {BUNDLE_ID} exactly once")
    app = apps[0]
    if app["marketplaceID"] != args.marketplace_id:
        fail(f"{args.source} has marketplaceID {app['marketplaceID']}, not {args.marketplace_id}")
    if any((entry["version"], entry["buildVersion"]) == (version, build) for entry in app["versions"]):
        fail(f"{version} ({build}) is already in {args.source}")

    base = args.base_url.rstrip("/")
    asset_urls = {key: f"{base}/{os.path.basename(path)}" for key, path in sorted(files.items())}
    entry = {
        "version": version,
        "buildVersion": build,
        "date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "localizedDescription": args.notes,
        "downloadURL": asset_urls["manifest"],
        "assetURLs": asset_urls,
        "size": os.path.getsize(variants[0]),
        "minOSVersion": info["MinimumOSVersion"],
    }
    app["versions"].insert(0, entry)
    app["appPermissions"] = {"entitlements": entitlements, "privacy": privacy}

    with open(args.source, "w", encoding="utf-8") as handle:
        json.dump(source, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    for path in sorted(files.values()):
        print(path)


if __name__ == "__main__":
    main()
