#!/usr/bin/env python3
"""Render the four Dock variants from one editable SVG. Classic is independent."""
import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Resources/AppIcon.svg"
RESOURCES = ROOT / "Sources/SpaceHelperApp/Resources"
SVG = "{http://www.w3.org/2000/svg}"
ET.register_namespace("", SVG[1:-1])

# Ember's colors live in the SVG so it also opens directly in a vector editor.
PALETTES = {
    "Graphite": dict(background=("#34383e", "#171b20", "#090b0f"), dot="#ffffff",
                     upper=("#e0e4e9", "#b9c0ca"), lower=("#a3aab5", "#838b99"), right=("#7e8691", "#616974")),
    "Silver": dict(background=("#fcfdff", "#e7edf3", "#c2cddc"), dot="#0c1624",
                   upper=("#263445", "#152334"), lower=("#485972", "#36465b"), right=("#8495ac", "#6b7d96")),
    "Signal": dict(background=("#222932", "#11161c", "#080b0f"), dot="#46ccff",
                   upper=("#dce6ef", "#b1bfce"), lower=("#94a6ba", "#778ca4"), right=("#65798f", "#4b5c73")),
}


def artwork(name):
    root = ET.parse(SOURCE).getroot()
    if name != "Ember":
        colors = PALETTES[name]
        defs = root.find(SVG + "defs")
        elements = {node.get("id"): node for node in root.iter() if "id" in node.attrib}
        elements["shadow"].find(SVG + "feFlood").set("flood-color", "#061026")
        rim = elements["rim"]
        for stop, offset, color, opacity in zip(rim, ("0", ".3", "1"),
                                                ("#ffffff", "#c9d8ed", "#000916"), (".42", ".12", ".28")):
            stop.attrib.update({"offset": offset, "stop-color": color, "stop-opacity": opacity})
        background = elements["background"]
        background.attrib.update(x1=".12", x2=".8")
        background[:] = []
        for offset, color in zip(("0", ".5", "1"), colors["background"]):
            ET.SubElement(background, SVG + "stop", {"offset": offset, "stop-color": color})
        elements["dot"].set("fill", colors["dot"])
        for tile in ("upper", "lower", "right"):
            paint = tile + "Gradient"
            gradient = ET.SubElement(defs, SVG + "linearGradient", id=paint, x1="0", x2="0", y1="0", y2="1")
            for offset, color in enumerate(colors[tile]):
                ET.SubElement(gradient, SVG + "stop", {"offset": str(offset), "stop-color": color})
            elements[tile].set("fill", f"url(#{paint})")
    return ET.tostring(root)


def render(name, directory):
    svg = artwork(name)
    iconset = directory / f"Space{name}.iconset"
    iconset.mkdir()
    for points in (16, 32, 128, 256, 512):
        for scale, suffix in ((1, ""), (2, "@2x")):
            png = iconset / f"icon_{points}x{points}{suffix}.png"
            subprocess.run(["rsvg-convert", "-w", str(points * scale), "-o", png], input=svg, check=True)
    output = iconset.with_suffix(".icns")
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", output], check=True)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Report stale ICNS files without changing them")
    args = parser.parse_args()
    for tool in ("rsvg-convert", "iconutil"):
        if not shutil.which(tool):
            parser.error(f"Missing {tool}. Install librsvg and run on macOS.")
    with tempfile.TemporaryDirectory() as tmp:
        icons = [render(name, Path(tmp)) for name in ("Ember", *PALETTES)]
        stale = []
        for icon in icons:
            target = RESOURCES / icon.name
            if target.exists() and target.read_bytes() == icon.read_bytes():
                continue
            stale.append(icon.name)
            if not args.check:
                shutil.copyfile(icon, target)
        if stale and args.check:
            raise SystemExit("Out of date: " + ", ".join(stale))
        print("Updated " + ", ".join(stale) if stale else "All four Dock icons match the SVG and palettes.")


if __name__ == "__main__":
    main()
