#!/usr/bin/env python3
"""Compare a running legacy installation's saved totals without writing to it."""
import argparse
import csv
import datetime as dt
import json
from pathlib import Path
import time

REFERENCE_DATE = 978307200


def activity_minutes(archive):
    if archive['root'] != '/':
        return {}
    end = int(archive['saved'] + REFERENCE_DATE) // 60
    begin = (archive['began'] + REFERENCE_DATE) / 60
    gaps = [(g['start'] + REFERENCE_DATE, g['end'] + REFERENCE_DATE) for g in archive['gaps']]
    result = {}
    for raw, bucket in archive['minutes'].items():
        key = int(raw)
        if not begin <= key < end or any(a < (key+1)*60 and b > key*60 for a,b in gaps):
            continue
        # Absent buckets may represent a restart or a quiet minute.
        # Count only positive evidence of collection on the legacy host.
        total = bucket['rootDelta'] if 'segment' in bucket else bucket['paths'].get('/', 0)
        result[key] = (total, bucket['limited'],
                       bool(archive.get('unavailable', {}).get(str(key // 60))))
    return result


def capacity_minutes(lines, first, last):
    samples = {}
    for raw in lines:
        try:
            event = json.loads(raw)
            if event['category'] not in ('volume_capacity', 'volume_capacity_jump'):
                continue
            stamp = dt.datetime.fromisoformat(event['date'].replace('Z', '+00:00')).timestamp()
            if not (first*60-10 <= stamp < (last+1)*60):
                continue
            fields = event['details']
            samples[stamp] = (int(fields['capacityBytes']) - int(fields['availableBytes']),
                              int(fields['usedBytes /System/Volumes/Data']))
        except (ValueError, TypeError, KeyError):
            continue
    result = {}
    prev = baseline = None
    for stamp in sorted(samples):
        if prev is not None:
            if stamp - prev > 10:
                baseline = None
            elif int(stamp)//60 != int(prev)//60:
                key = int(prev)//60
                if baseline is not None and first <= key < last:
                    result[key] = tuple(x-y for x,y in zip(samples[prev], samples[baseline]))
                baseline = prev
        prev = stamp
    return result


def collect(home):
    folders = {}
    for base in (home / 'locations').glob('*.activity.json'):
        for path in (base.with_suffix('.json.recent'), base):
            try:
                archive = json.loads(path.read_bytes())['activity']
                if archive and archive['root'] == '/' and archive['saved'] + REFERENCE_DATE > time.time()-3600:
                    folders.update(activity_minutes(archive))
                    break
            except (OSError, ValueError, KeyError, TypeError):
                continue
    if not folders:
        return {}
    def lines():
        for name in ('volume-capacity.previous.jsonl', 'volume-capacity.jsonl'):
            try:
                with (home / 'Diagnostics' / name).open('rb') as stream:
                    yield from stream
            except FileNotFoundError:
                continue
    readings = capacity_minutes(lines(), min(folders), max(folders)+1)
    return {key: (*readings[key], *folders[key]) for key in folders.keys() & readings.keys()}


def report(path):
    with path.open() as stream:
        rows = {int(row['minute']): row for row in csv.DictReader(stream)}
    if not rows:
        print("No comparable minutes")
        return
    end = max(rows) + 1
    print('Saved summaries only. Queue progress unknown. Values in MB.')
    print('Hours  Minutes  Disk  Data  Directory  Data-Directory  AbsoluteGap  Limited  CoverageIssue')
    for hours in (1, 6, 12, 24):
        selected = [v for k, v in rows.items() if end - hours * 60 <= k < end]
        gaps = [int(r['data']) - int(r['directory']) for r in selected]
        print(hours, f'{len(selected)}/{hours*60}',
              *(round(sum(int(r[k]) for r in selected) / 1e6, 2) for k in ('disk', 'data', 'directory')),
              round(sum(gaps)/1e6, 2), round(sum(map(abs, gaps))/1e6, 2),
              *(sum(int(r[k]) for r in selected) for k in ('limited', 'coverage_issue')))


    residual = {key: int(r['data']) - int(r['directory']) for key, r in rows.items() if key >= end-1440}
    print('Largest residuals in MB and the sum across adjacent minutes')
    for k in sorted(residual, key=lambda key: -abs(residual[key]))[:10]:
        around = [residual.get(i) for i in (k-1, k, k+1)]
        print(dt.datetime.fromtimestamp(k*60).isoformat(), round(residual[k]/1e6, 2),
              'incomplete' if None in around else round(sum(around)/1e6, 2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--home', type=Path, default=Path.home() / 'Library/Application Support/SpaceHelper')
    parser.add_argument('--hours', type=int, choices=(0,24,48,72,168), default=0)
    parser.add_argument('--report', type=Path)
    args = parser.parse_args()
    if args.report:
        return report(args.report)
    deadline = time.time() + args.hours*3600
    seen = {}
    print('minute,disk,data,directory,limited,coverage_issue', flush=True)
    while True:
        for key, row in sorted(collect(args.home).items()):
            if seen.get(key) != row:
                print(key, *map(int, row), sep=',', flush=True)
                seen[key] = row
        remaining = deadline - time.time()
        if remaining <= 0:
            return
        time.sleep(min(600, remaining))


if __name__ == '__main__':
    main()
