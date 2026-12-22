#!/usr/bin/env python3
"""Builds the Chrome Web Store upload: browser-extension/dist/benson-browser-extension-<version>.zip.

The store refuses a manifest with a "key" field on a new item, so it is left out of the zip (it only fixes
the id of the unpacked development build). Every file the manifest names must exist; anything else in
the folder (tests, notes, .DS_Store) is not packed. The zip is the same bytes for the same sources.

    python3 browser-extension/scripts/build_zip.py [--version 1.0.1]
"""
import argparse
import hashlib
import json
import pathlib
import re
import sys
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXTENSION = ROOT / "extension"
DIST = ROOT / "dist"
PACKED = ["background.js", "content.js", "popup.html", "popup.js", "lib/protocol.js", "lib/sites.js"]


def manifest_files(manifest):
    """Files the manifest itself points at."""
    files = {manifest["background"]["service_worker"], manifest["action"]["default_popup"]}
    files.update(manifest.get("icons", {}).values())
    files.update(manifest["action"].get("default_icon", {}).values())
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--version", help="version to put in the zipped manifest (for example 1.0.1)")
    args = parser.parse_args()

    manifest = json.loads((EXTENSION / "manifest.json").read_text(encoding="utf-8"))
    manifest.pop("key", None)
    if args.version:
        if not re.fullmatch(r"\d+(\.\d+){0,3}", args.version):
            sys.exit(f"error: {args.version} is not a Chrome extension version (1 to 4 dot-separated numbers)")
        manifest["version"] = args.version

    files = sorted(set(PACKED) | manifest_files(manifest))
    missing = [f for f in files if not (EXTENSION / f).is_file()]
    if missing:
        sys.exit(f"error: missing from browser-extension/extension: {', '.join(missing)}")

    DIST.mkdir(exist_ok=True)
    out = DIST / f"benson-browser-extension-{manifest['version']}.zip"
    entries = [("manifest.json", (json.dumps(manifest, indent=2) + "\n").encode("utf-8"))]
    entries += [(f, (EXTENSION / f).read_bytes()) for f in files]
    with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for name, data in entries:
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.external_attr = 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            zf.writestr(info, data)

    digest = hashlib.sha256(out.read_bytes()).hexdigest()
    print(f"{out.relative_to(ROOT.parent)}  {out.stat().st_size} bytes  sha256 {digest}")
    print(f"version {manifest['version']}, {len(entries)} files, no \"key\" field")


if __name__ == "__main__":
    main()
