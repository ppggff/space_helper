import datetime as dt
import json
from pathlib import Path
import tempfile
import unittest

from reconcile_capacity import read_minutes, summarize, contiguous_gaps, queue_health
from shadow_capacity import REFERENCE_DATE, activity_minutes, capacity_minutes


class ReconciliationTests(unittest.TestCase):
    def test_continuous_windows_do_not_bridge_unknown_minutes(self):
        rows = {key: (0, 100, 50) for key in range(1, 61)}
        rows[59] = (0, 0, 50)
        self.assertEqual(dict(contiguous_gaps(rows, 60)), {1: 50, 5: 150, 15: 650, 60: 2900})
        rows[58] = None
        self.assertEqual(dict(contiguous_gaps(rows, 60)), {1: 50, 5: None, 15: None, 60: None})

    def test_health_reads_both_generations_once(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            row = json.dumps(dict(category='events', date='2026-01-01T00:00:00Z',
                                  details=dict(source='live', oldestEventMilliseconds='125.5',
                                               pendingEvents='1', deferredEvents='2', deepQueue='3',
                                               failed='false', eventQueueCaughtUp='false')))
            for name in ('monitor-a.previous.jsonl', 'monitor-a.jsonl', 'ui-monitor-a.jsonl'):
                (directory / name).write_text(row + '\n{"events":')
            rows = queue_health(directory, 1767225601)
            self.assertEqual(len(rows), 2)
            self.assertEqual(rows[0][1:], (125.5, 1, 2, 3, False, False))

    def test_legacy_shadow_excludes_gaps_partial_and_unobserved_minutes(self):
        bucket = {'paths': {'/': 17, '/private': 6}, 'limited': True}
        history = dict(root='/', began=1, saved=250, gaps=[dict(start=125, end=130)],
                       minutes={str(REFERENCE_DATE//60 + key): bucket for key in (0, 1, 2, 4)})
        self.assertEqual(activity_minutes(history), {REFERENCE_DATE//60+1: (17, True, False)})

        bucket.clear()
        bucket.update(segment='a'*64, rootDelta=-17, limited=False)
        self.assertEqual(activity_minutes(history), {REFERENCE_DATE//60+1: (-17, False, False)})

        def row(t):
            stamp = dt.datetime.fromtimestamp(t, dt.timezone.utc).isoformat()
            details = {'capacityBytes': 500, 'availableBytes': 500-t, 'usedBytes /System/Volumes/Data': 2*t}
            return json.dumps(dict(date=stamp, category='volume_capacity', details=details))
        lines = [row(t) for t in range(50, 191, 5) if not 130 <= t <= 155]
        self.assertEqual(capacity_minutes(lines + lines + ['{'], 1, 3), {1: (60, 120)})

    def test_rotated_logs_and_partial_minutes(self):
        def row(key, state="sampled", delta=500_000_000, **evidence):
            stamp = dt.datetime.fromtimestamp(key * 60, dt.timezone.utc).isoformat()
            return json.dumps(dict(category="capacity_reconciliation", date=stamp,
                                   details=dict(status=state, diskDeltaBytes="200", dataDeltaBytes=str(delta),
                                                directoryDeltaBytes="0", **evidence))) + "\n"

        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            (directory / "volume-capacity.previous.jsonl").write_text(row(60) + row(61) + row(62))
            (directory / "volume-capacity.jsonl").write_text(
                row(62, "unverified") + row(63, "missingCapacity") + row(120, delta=-500_000_000)
                + row(121, incompleteCoverage="true", coverageDenials="2", possiblySharedPathDeltaBytes="-4096")
                + '{"category":"capacity_reconciliation",')
            evidence = {}
            minutes = read_minutes(directory, evidence=evidence)
            self.assertEqual(evidence[62], (None, None, None))
            self.assertEqual(evidence[121], ("true", 2, -4096))
            self.assertEqual(summarize(minutes, 120, 1), (2, 400, 0, 0, {61: 500_000_000, 120: -500_000_000}))
            self.assertEqual(summarize(minutes, 120, 6)[0], 3)
            self.assertEqual(summarize(minutes, 3000, 24)[0], 0)


if __name__ == "__main__":
    unittest.main()
