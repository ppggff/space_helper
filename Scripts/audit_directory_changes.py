#!/usr/bin/env python3
"""Compare two naturally saved checkpoints without requesting a save or scan."""
import argparse
import os
from datetime import datetime
from pathlib import Path
import subprocess
import tempfile
import time


def capture(index, folder, label, earliest, deadline):
    base = index.with_suffix(".activity.json")
    recent = base.with_suffix(".json.recent")
    files = [index, index.with_suffix(".shidx.delta"), base, recent]

    def stamps():
        def stamp(path):
            try:
                info = path.stat()
                return info.st_ino, info.st_mtime_ns, info.st_size
            except FileNotFoundError:
                return None
        return [stamp(path) for path in files]

    while time.monotonic() < deadline:
        before = stamps()
        if before[0] and before[2]:
            saved = max(s[1] for s in before[:2] if s)
            history = max(s[1] for s in before[2:] if s)
            if saved >= earliest and history >= saved:
                try:
                    for path, stamp in zip(files, before):
                        target = folder / (label + path.name[len(index.stem):])
                        if stamp:
                            subprocess.run(["/bin/cp", "-c", path, target], check=True)
                        elif target.exists():
                            target.unlink()
                except subprocess.CalledProcessError:
                    if stamps() == before:
                        raise
                if stamps() == before:
                    return saved
        time.sleep(5)
    raise SystemExit("Timed out waiting for comparable saves. No scan or save was requested.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index", type=Path)
    parser.add_argument("--minutes", type=int, default=5, choices=range(2, 46))
    parser.add_argument("--ledger-since", help="Known ledger start with UTC offset, e.g. 2026-01-01T12:00:00+08:00")
    parser.add_argument("--show-paths", action="store_true", help="Print private paths for local troubleshooting")
    args = parser.parse_args()
    env = os.environ.copy()
    env.pop("DIRECTORY_AUDIT_LEDGER_SINCE", None)
    env["DIRECTORY_AUDIT_SHOW_PATHS"] = "1" if args.show_paths else "0"
    if args.ledger_since:
        try:
            since = datetime.fromisoformat(args.ledger_since.replace("Z", "+00:00"))
        except ValueError:
            parser.error("Expected an ISO 8601 date with UTC offset")
        if since.utcoffset() is None or since.microsecond:
            parser.error("Include a UTC offset and use whole seconds")
        env["DIRECTORY_AUDIT_LEDGER_SINCE"] = since.isoformat()
    if not args.index.is_file() or args.index.suffix != ".shidx":
        parser.error("Expected a saved .shidx file")
    with tempfile.TemporaryDirectory(prefix="directory-audit-") as folder:
        deadline = time.monotonic() + (args.minutes + 12) * 60
        start = capture(args.index, Path(folder), "a", 0, deadline)
        capture(args.index, Path(folder), "b", start + args.minutes * 60_000_000_000, deadline)
        return subprocess.run(
            ["swift", "test", "-c", "release", "--filter", "SavedDirectoryAuditTests"],
            env=dict(env, DIRECTORY_AUDIT_COPIES=folder),
            cwd=Path(__file__).resolve().parents[1],
        ).returncode


if __name__ == "__main__":
    raise SystemExit(main())
