"""Exercise the local installer settings boundary without launching the app."""
from copy import deepcopy
import unittest
from unittest.mock import patch

from daily_handoff import DailyHandoff, HandoffError


class DailyHandoffTests(unittest.TestCase):
    def setUp(self):
        self.before = dict(
            locations=[
                dict(id="a", path="/", kind="customDirectory", isEnabled=True,
                     excludedPaths=["/tmp", "/bin"], excludedDisks=["skip"]),
                dict(id="b", path="/Volumes/Test", isEnabled=True, datasetID="index",
                     volumeUUID="disk", volumeRoot="/", excludedPaths=[]),
            ],
            activeIDs=["a", "b"], selectedID="a", fileMonitoringRequested=True,
            restrictedMonitoring=True, diskRules={"disk": ["a", "b"]},
        )
        self.plan = DailyHandoff(self.before)

    def test_stopped_client_may_clear_some_or_all_active_ids(self):
        for active in ([], ["a"], ["b", "a"]):
            self.plan.check_configuration(dict(self.before, activeIDs=active))
        without_ids = dict(self.before)
        del without_ids["activeIDs"]
        self.plan.check_configuration(without_ids)

    def test_order_and_dashboard_changes_do_not_block_the_exchange(self):
        saved = deepcopy(self.before)
        saved["locations"][0]["excludedPaths"].reverse()
        saved["locations"].reverse()
        saved["activeIDs"].reverse()
        saved["diskRules"]["disk"].reverse()
        saved["dashboardView"] = {}
        self.plan.check_configuration(saved)
        self.plan.wait_for_restart(lambda: saved, timeout=0)

    def test_changes_to_the_monitored_data_are_rejected_even_when_stopped(self):
        for key, value in dict(id="c", path="/other", datasetID="other", isEnabled=False,
                               volumeUUID="another", excludedPaths=["/other"],
                               includesDisks=False, excludedDisks=["other"], monitoredDisks=["other"]).items():
            with self.subTest(key=key):
                saved = deepcopy(self.before)
                saved["locations"][1][key] = value
                saved["activeIDs"] = []
                with self.assertRaisesRegex(HandoffError, "locations"):
                    self.plan.check_configuration(saved)

    def test_reject_removals_and_setting_changes_without_waiting(self):
        for key, value in dict(pendingRemovalIDs=["b"], selectedID="b", restrictedMonitoring=False,
                               fileMonitoringRequested=False, diskRules={}, allowedDisks=["other"]).items():
            with self.subTest(key=key), patch("daily_handoff.time.sleep") as sleep:
                saved = dict(self.before, activeIDs=[], **{key: value})
                with self.assertRaises(HandoffError):
                    self.plan.wait_for_restart(lambda: saved)
                sleep.assert_not_called()

    def test_reject_ambiguous_baseline(self):
        for change in (dict(activeIDs=["a", "a"]), dict(pendingRemovalIDs=["a"]),
                       dict(activeIDs=["missing"]), dict(fileMonitoringRequested=False),
                       dict(locations=self.before["locations"] * 2)):
            with self.assertRaises(HandoffError):
                DailyHandoff(dict(self.before, **change))

    def test_restart_retries_only_runtime_changes(self):
        snapshots = iter(dict(self.before, activeIDs=active) for active in ([], ["b"], ["b", "a"]))
        with patch("daily_handoff.time.sleep") as sleep:
            restored = self.plan.wait_for_restart(lambda: next(snapshots))
        self.assertEqual(sleep.call_count, 2)
        self.assertEqual(restored["activeIDs"], ["b", "a"])

    def test_restart_fails_if_a_location_is_still_missing_or_replaced(self):
        for active in ([], ["a"], ["a", "c"], ["a", "b", "c"]):
            with self.assertRaisesRegex(HandoffError, "did not settle"):
                self.plan.wait_for_restart(lambda: dict(self.before, activeIDs=active), timeout=0)


if __name__ == "__main__":
    unittest.main()
