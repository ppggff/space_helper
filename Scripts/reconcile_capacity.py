#!/usr/bin/env python3
"""Summarize closed, comparable startup-volume minutes. Never read directory names."""
import argparse
import datetime as dt
import json
from pathlib import Path
import time


def read_minutes(directory):
    result = {}
    for name in ("volume-capacity.previous.jsonl", "volume-capacity.jsonl"):
        path = directory / name
        if not path.is_file():
            continue
        with path.open("rb") as stream:
            for line in stream:
                if b'"capacity_reconciliation"' not in line:
                    continue
                try:
                    event = json.loads(line)
                    if event["category"] != "capacity_reconciliation":
                        continue
                    end = dt.datetime.fromisoformat(event["date"].replace("Z", "+00:00"))
                    details = event["details"]
                    key = int(end.timestamp()) // 60
                    result[key] = None
                    if details["status"] == "sampled":
                        fields = ("diskDeltaBytes", "dataDeltaBytes", "directoryDeltaBytes")
                        result[key] = tuple(int(details[field]) for field in fields)
                except (KeyError, TypeError, ValueError):
                    continue  # Ignore a partially written last line.
    return result


def summarize(minutes, end, hours):
    rows = {key: row for key, row in minutes.items() if end - hours * 60 < key <= end and row is not None}
    disk, data, folders = (sum(row[i] for row in rows.values()) for i in range(3))
    residuals = {key: row[1] - row[2] for key, row in rows.items()}
    return len(rows), disk, data, folders, residuals


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, nargs="?",
                        default=Path.home() / "Library/Application Support/SpaceHelper/Diagnostics")
    args = parser.parse_args()
    minutes = read_minutes(args.directory)
    end = int(time.time()) // 60
    print("MB, matched minutes only. Missing and unverified minutes are excluded.")
    print("Window  Matched    Disk     Data   Folders  Data-Folders  SumAbsGap  >=500MB")
    for hours in (1, 6, 12, 24):
        count, disk, data, folders, gaps = summarize(minutes, end, hours)
        print(f"{hours:>4}h  {count:>4}/{hours*60:<4}", end="")
        if not count:
            print("  no comparable samples")
            continue
        print(f"{disk/1e6:8.1f} {data/1e6:8.1f} {folders/1e6:9.1f} {(data-folders)/1e6:12.1f}"
              f" {sum(map(abs, gaps.values()))/1e6:10.1f} {sum(abs(v)>=500_000_000 for v in gaps.values()):8}")
    for key, gap in sorted(gaps.items(), key=lambda pair: -abs(pair[1]))[:10]:
        if abs(gap) < 500_000_000:
            break
        when = dt.datetime.fromtimestamp((key - 1) * 60)
        envelope = (sum(gaps[k] for k in range(key-1, key+2)) / 1e6
                    if key-1 in gaps and key+1 in gaps else None)
        around = "incomplete" if envelope is None else f"{envelope:+.1f} MB"
        print(f"{when:%Y-%m-%d %H:%M}  {gap/1e6:+.1f} MB  including adjacent minutes: {around}")


if __name__ == "__main__":
    main()
