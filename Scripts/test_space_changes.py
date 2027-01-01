"""Acceptance of closed-window attribution and persistent history on a real monitored folder."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time


def run(binary, root):
    a, b = root / 'A', root / 'B'
    a.mkdir()
    b.mkdir()
    original = a / 'old'
    original.write_bytes(os.urandom(131072))
    old_size = original.stat().st_blocks * 512
    # Directory rows use rolling history across restarts. A pre-existing
    # leaf has no matching creation in that window, so its deletion must
    # remain visible as a negative row even after its parent disappears.
    bundle = a / 'bundle'
    bundle.mkdir()
    leaf = bundle / 'leaf'
    leaf.write_bytes(os.urandom(4096))
    leaf_size = leaf.stat().st_blocks * 512
    assert leaf_size > 0
    proc = subprocess.Popen([binary, '--test-api', str(root)], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    def ask(op, **fields):
        proc.stdin.write(json.dumps(dict(op=op, **fields)).encode() + b'\n')
        proc.stdin.flush()
        assert select.select([proc.stdout], [], [], 30)[0], op
        ans = json.loads(proc.stdout.readline())
        assert ans['ok'], ans
        return ans['result']

    def until(read, check):
        deadline = time.monotonic() + 45
        while True:
            value = read()
            if check(value): return value
            if time.monotonic() >= deadline: raise AssertionError(value)
            time.sleep(.1)

    def changes(interval):
        return {r['path']: r['deltaBytes'] for r in ask('changes', interval=interval)['rows']}

    try:
        assert ask('status')['rootSessionDeltaBytes'] == 0
        ask('window', visible=False)
        original.rename(b / 'moved')
        new = b / 'new'
        new.write_bytes(os.urandom(65536))
        size = new.stat().st_blocks * 512
        until(lambda: ask('status'), lambda v: v['rootSessionDeltaBytes'] == size)
        ask('window', visible=True)
        trend = ask('changes', interval='minute')['trend']
        assert trend['resolutionSeconds'] == 1 and trend['points'][-1]['netBytes'] == size, trend
        times = [point['unixSeconds'] for point in trend['points']]
        assert times == sorted(set(times)), trend
        expected = {'A': -old_size, 'B': old_size + size}
        until(lambda: changes('fiveMinutes'), lambda d: d == expected)
        for order in (['B', 'A'], ['A', 'B']):
            sorted_rows = ask('sort', field='change')
            assert sorted_rows['sort'] == 'change' and [row['path'] for row in sorted_rows['rows']] == order, sorted_rows
        assert ask('search', query='new')['sort'] == 'allocated'
        restored = ask('search', query='')
        assert restored['sort'] == 'change' and restored['ascending'], restored
        ask('open', path='A')
        assert changes('fiveMinutes') == {'A/old': -old_size}
        ask('parent')
        ask('restart')
        assert ask('status')['rootSessionDeltaBytes'] == 0
        for interval in ('day', 'week'):
            assert changes(interval) == expected
            assert ask('changes', interval=interval)['gap']
        ask('open', path='B')
        assert changes('day') == {'B/moved': old_size, 'B/new': size}
        assert ask('changes', interval='day')['rootNetBytesPerSecond'] == 0
        ask('parent')
        added = root / 'added'
        added.mkdir()
        growth = added / 'leaf'
        growth.write_bytes(os.urandom(4096))
        growth_size = growth.stat().st_blocks * 512
        assert growth_size > 0
        until(lambda: changes('day'), lambda d: d.get('added') == growth_size)
        ask('restart')
        assert ask('status')['rootSessionDeltaBytes'] == 0
        leaf.unlink()
        bundle.rmdir()
        until(lambda: ask('status'), lambda v: v['rootSessionDeltaBytes'] == -leaf_size)
        until(lambda: changes('day'), lambda d: d == {**expected, 'A': -old_size - leaf_size, 'added': growth_size})
        lost = ask('changes', path='A/bundle', interval='day')
        assert lost['rows'] == [{'path': 'A/bundle/leaf', 'deltaBytes': -leaf_size}], lost
        ask('quit')
        assert proc.wait(timeout=10) == 0
    finally:
        proc.stdin.close()
        if proc.poll() is None:
            try: proc.wait(timeout=10)
            except subprocess.TimeoutExpired: proc.kill(); proc.wait()


if __name__ == '__main__':
    fixture_parent = Path(__file__).resolve().parents[1] / 'build'
    fixture_parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=fixture_parent, prefix='sh-activity-') as folder:
        run(Path(sys.argv[1]).resolve(), Path(folder))
    print('PASS closed-window move, nested growth and shrinkage, deleted row, restart, 24h and 7d')
