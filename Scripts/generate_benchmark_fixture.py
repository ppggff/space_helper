#!/usr/bin/env python3
import argparse
import json
import os
from pathlib import Path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("--directories", type=int, default=256)
    parser.add_argument("--files-per-directory", type=int, default=390)
    args = parser.parse_args()

    root = args.root.resolve()
    marker = root / ".space-helper-fixture.json"
    expected = {
        "directories": args.directories,
        "filesPerDirectory": args.files_per_directory,
    }
    if marker.exists():
        if json.loads(marker.read_text()) != expected:
            raise SystemExit("Fixture parameters differ; choose a new fixture directory")
        print(root)
        return
    if root.exists() and any(root.iterdir()):
        raise SystemExit("Refusing to populate a non-empty directory without a fixture marker")

    root.mkdir(parents=True, exist_ok=True)
    payload = b"space-helper-benchmark\n" + bytes(41)
    for directory_index in range(args.directories):
        directory = root / f"dir-{directory_index:04d}"
        directory.mkdir()
        for file_index in range(args.files_per_directory):
            path = directory / f"file-{file_index:04d}.txt"
            with open(path, "wb") as file:
                file.write(payload)
    marker.write_text(json.dumps(expected, sort_keys=True))
    print(root)


if __name__ == "__main__":
    main()
