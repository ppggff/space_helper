"""Settings checks for a local daily upgrade. The CLI only reads saved snapshots."""

import argparse
import json
from pathlib import Path
import time


class HandoffError(ValueError):
    pass


def _ids(settings):
    ids = settings["activeIDs"]
    if not isinstance(ids, list) or len(set(ids)) != len(ids):
        raise HandoffError("Invalid activeIDs")
    return frozenset(ids)


def _configuration(settings):
    if settings.get("pendingRemovalIDs"):
        raise HandoffError("A location removal is pending")
    if not isinstance(settings.get("fileMonitoringRequested"), bool):
        raise HandoffError("Expected explicit monitoring settings")
    locations = {}
    for item in settings["locations"]:
        key = item["id"]
        if key in locations or not item["path"] or not isinstance(item["isEnabled"], bool):
            raise HandoffError("Invalid monitoring location")
        location = dict(item)
        for field in ("excludedPaths", "excludedDisks", "monitoredDisks"):
            location[field] = frozenset(item.get(field, []))
        locations[key] = location
    return {
        "locations": locations,
        "selectedID": settings["selectedID"],
        "fileMonitoringRequested": settings["fileMonitoringRequested"],
        "restrictedMonitoring": settings.get("restrictedMonitoring", False),
        "allowedDisks": frozenset(settings.get("allowedDisks", [])),
        "diskRules": {key: frozenset(paths) for key, paths in settings.get("diskRules", {}).items()},
    }


class DailyHandoff:
    """Capture the running state before asking the old client to quit."""

    def __init__(self, before):
        self.configuration = _configuration(before)
        self.running = _ids(before)
        enabled = {key for key, item in self.configuration["locations"].items() if item["isEnabled"]}
        if not self.running <= enabled:
            raise HandoffError("Active location missing or disabled before shutdown")
        if self.running and not self.configuration["fileMonitoringRequested"]:
            raise HandoffError("Monitoring is stopping")

    def check_configuration(self, settings):
        # MonitoringCatalog.syncActivity() clears activeIDs on exit. DailyHost
        # restores from the requested configuration, not this transient set.
        current = _configuration(settings)
        for field, expected in self.configuration.items():
            if current[field] != expected:
                raise HandoffError(f"Monitoring configuration changed ({field})")

    def wait_for_restart(self, read_settings, *, timeout=90):
        """Only retry runtime convergence. Never repeat the shutdown or exchange."""
        deadline = time.monotonic() + timeout
        while True:
            settings = read_settings()
            self.check_configuration(settings)
            actual = _ids(settings)
            if actual == self.running:
                return settings
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                missing = len(self.running - actual)
                extra = len(actual - self.running)
                raise HandoffError(f"Active locations did not settle ({missing} missing, {extra} extra)")
            time.sleep(min(0.5, remaining))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("before", "stopped", "restarted"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    handoff = DailyHandoff(json.loads(args.before.read_bytes()))
    handoff.check_configuration(json.loads(args.stopped.read_bytes()))
    handoff.wait_for_restart(lambda: json.loads(args.restarted.read_bytes()), timeout=0)
    print("Monitoring settings and active locations match")


if __name__ == "__main__":
    main()
