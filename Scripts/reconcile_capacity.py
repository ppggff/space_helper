#!/usr/bin/env python3
"""Summarize closed, comparable startup-volume minutes. Never read directory names."""
import argparse
from collections import Counter
import datetime as dt
import json
from pathlib import Path
import time


def optional_integer(value):
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def read_minutes(directory, boundaries=None, evidence=None):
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
                    if boundaries is not None:
                        boundaries[key] = (details.get('boundaryStatus', details.get('status', 'unknown')),
                                           details.get('queueEmptyAtSample'), details.get('boundaryWaitMilliseconds'))
                    if evidence is not None:
                        evidence[key] = (details.get("incompleteCoverage"),
                                         optional_integer(details.get("coverageDenials")),
                                         optional_integer(details.get("possiblySharedPathDeltaBytes")))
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


def queue_health(directory, end, span=3600):
    """Event records are batch observations, not uniformly spaced time samples."""
    samples = []
    for suffix in ('', '.previous'):
        for path in directory.glob('monitor-*' + suffix + '.jsonl'):
            if path.name.endswith('.previous.jsonl') != bool(suffix):
                continue
            with path.open('rb') as stream:
                for raw in stream:
                    if b'"events"' not in raw:
                        continue
                    try:
                        event = json.loads(raw)
                        details = event['details']
                        if event['category'] != 'events' or details['source'] != 'live':
                            continue
                        t = dt.datetime.fromisoformat(event['date'].replace('Z', '+00:00')).timestamp()
                        if end-span <= t < end:
                            samples.append((t, float(details['oldestEventMilliseconds']),
                                            int(details['pendingEvents']), int(details['deferredEvents']),
                                            int(details['deepQueue']), details['failed'] == 'true',
                                            details['eventQueueCaughtUp'] == 'true'))
                    except (ValueError, KeyError, TypeError):
                        continue
    return sorted(samples)


def health_report(samples, end):
    if not samples:
        return
    def percentile(values, p):
        return sorted(values)[int((len(values)-1)*p)]
    print('Live batch observations (all monitor logs), first to last:',
          *(dt.datetime.fromtimestamp(row[0]).isoformat() for row in (samples[0], samples[-1])))
    print('Batches', len(samples), 'failed', sum(row[5] for row in samples),
          'queue empty', sum(row[6] for row in samples))
    for i, label in enumerate(('oldest ms', 'pending', 'deferred', 'deep'), 1):
        values = [row[i] for row in samples]
        print(label, 'p95 / max', round(percentile(values, .95), 1), '/', round(max(values), 1))
    print('Backlog trend, 5-minute p95 by observed batches (oldest ms, pending + deferred + deep)')
    for start in range(end-3600, end, 300):
        group = [row for row in samples if start <= row[0] < start+300]
        if group:
            print(dt.datetime.fromtimestamp(start).strftime('%H:%M'), len(group),
                  round(percentile([r[1] for r in group], .95), 1),
                  percentile([sum(r[2:5]) for r in group], .95))


def contiguous_gaps(minutes, end):
    for count in (1, 5, 15, 60):
        rows = [minutes.get(k) for k in range(end-count+1, end+1)]
        yield count, None if None in rows else sum(r[1]-r[2] for r in rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, nargs="?",
                        default=Path.home() / "Library/Application Support/SpaceHelper/Diagnostics")
    args = parser.parse_args()
    boundaries = {}
    evidence = {}
    minutes = read_minutes(args.directory, boundaries, evidence)
    end = int(time.time()) // 60
    hour = [v for k,v in boundaries.items() if end-60 < k <= end]
    print('Last hour, boundary outcomes:', dict(Counter(r[0] for r in hour)), 'missing', 60-len(hour))
    print('Completed after observing outstanding work:', sum(r[:2] == ('complete', 'false') for r in hour))
    recent = [row for key, row in evidence.items() if end-60 < key <= end]
    print('Last hour, coverage incomplete:', sum(row[0] == 'true' for row in recent),
          'coverage unknown:', sum(row[0] is None for row in recent))
    denials = [row[1] for row in recent if row[1] is not None]
    print('Last hour, access denials:', sum(denials) if denials else 'unknown',
          '(reported by', len(denials), 'samples)')
    shared = [row[2] for row in recent if row[2] is not None]
    if shared:
        print(f'Possibly shared file path delta: {sum(shared)/1e6:+.2f} MB (included in folder totals)')
    print('Continuous windows ending at the last closed minute (Data - directories, MB)')
    for count, gap in contiguous_gaps(minutes, end):
        print(f'{count:2} min', 'incomplete' if gap is None else f'{gap/1e6:+.2f}')
    print("MB, queue-complete minutes only. Coverage can still be incomplete.")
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

    health_report(queue_health(args.directory, end*60), end*60)


if __name__ == "__main__":
    main()
