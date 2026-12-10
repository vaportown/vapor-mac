# Copyright 2026 XTE Industries LLC
# SPDX-License-Identifier: FSL-1.1-MIT

"""Render the existing canonical Vapor vector mark into the iOS icon asset."""
from pathlib import Path
import json
import subprocess
import tempfile
from PIL import Image

root = Path(__file__).resolve().parent.parent
mark = (root / "Sources/VaporApp/Resources/vapor-mark.svg").read_text()
inner = mark[mark.index(">") + 1:mark.rindex("</svg>")].replace('fill="currentColor"', 'fill="#f2f2f0"')
svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><rect width="100" height="100" fill="#18191d"/><g transform="translate(10 10) scale(.8)">' + inner + '</g></svg>'
asset = root / "Sources/VaporIOS/Assets.xcassets/AppIcon.appiconset"
asset.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="vapor-ios-icon-") as temporary:
    source = Path(temporary) / "icon.svg"
    raster = Path(temporary) / "icon.png"
    source.write_text(svg)
    subprocess.run(["rsvg-convert", "-w", "1024", "-h", "1024", str(source), "-o", str(raster)], check=True)
    with Image.open(raster) as image:
        image.convert("RGB").save(asset / "AppIcon.png")
(asset / "Contents.json").write_text(json.dumps({"images": [{"filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}], "info": {"author": "xcode", "version": 1}}, indent=2) + "\n")
(asset.parent / "Contents.json").write_text('{"info":{"author":"xcode","version":1}}\n')
