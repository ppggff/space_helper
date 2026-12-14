"""Offline public component and content guard tests. No remote operations."""
import importlib.util
import os
import plistlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from monitor_service import write_job
import public_review as review

spec = importlib.util.spec_from_file_location("release", Path(__file__).with_name("release-macos.py"))
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseTests(unittest.TestCase):
    def test_public_build_is_independent_of_daily_shell(self):
        with patch.dict(os.environ, {"SPACE_HELPER_RESTRICTED_MONITOR": "0", "SPACE_HELPER_PREVIEW_DATA_DIR": "/tmp",
                                     "SPACE_HELPER_INDEXER_ONLY": "1"}):
            env = release.release_environment()
            self.assertEqual(env["SPACE_HELPER_DAILY_MONITOR"], "1")
            self.assertEqual(env["SPACE_HELPER_RESTRICTED_MONITOR"], "1")
            self.assertNotIn("SPACE_HELPER_INDEXER_ONLY", env)
            self.assertNotIn("SPACE_HELPER_PREVIEW_DATA_DIR", env)

    def test_agent_and_privileged_component_checks(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(release, "run") as codesign:
            app = Path(tmp)
            flags = {"SpaceHelperDailyMonitor": True, "SpaceHelperRestrictedMonitor": True}
            jobs = {}
            for role, folder in [("indexer", "MacOS"), ("privileged", "Library/Helpers")]:
                exe = app / "Contents" / folder / ("space-helper-" + role)
                exe.parent.mkdir(parents=True)
                exe.write_bytes(b"test")
                exe.chmod(0o700)
                jobs[role] = write_job(app, release.BUNDLE_ID, role)
            release.verify_components(app, flags)
            self.assertEqual([call.args[-1] for call in codesign.call_args_list],
                             [app / job["BundleProgram"] for job in jobs.values()])
            for bad in [{}, {"SpaceHelperDailyMonitor": True}, {"SpaceHelperRestrictedMonitor": True},
                        dict(flags, SpaceHelperPreviewDataDirectory=tmp)]:
                with self.assertRaises(ValueError):
                    release.verify_components(app, bad)
            for part in ["Library/Helpers/extra", "Library/LaunchDaemons/extra.plist",
                         "Library/LaunchAgents/extra.plist", "MacOS/space-helper-privileged"]:
                addition = app / "Contents" / part
                addition.touch()
                with self.assertRaises(ValueError):
                    release.verify_components(app, flags)
                addition.unlink()
            for role, job in jobs.items():
                program = app / job["BundleProgram"]
                program.write_bytes(b"changed")
                with self.assertRaises(ValueError):
                    release.verify_components(app, flags)
                program.write_bytes(b"test")
                plist, = app.rglob(release.BUNDLE_ID + "." + role + ".plist")
                plist.write_bytes(plistlib.dumps(dict(job, RunAtLoad=role == "privileged")))
                with self.assertRaises(ValueError):
                    release.verify_components(app, flags)
                plist.write_bytes(plistlib.dumps(job))
            release.verify_components(app, flags)

    def test_only_reviewed_test_versions_ignore_two_fictional_usernames(self):
        path = "Tests/SpaceHelperCoreTests/ValidationTests.swift"
        blob = next(iter(review.REVIEWED_FIXTURES))
        sample = b"/Users/" + b"alice/project"
        for filename, oid, data, expected in [
            (path, blob, sample, False),
            (path, "new-version", sample, True),
            ("Notes.md", blob, sample, True),
            (path, blob, b"/Users/" + b"not-a-fixture/doc", True),
            (path, blob, b"ghp" + b"_" + b"X" * 32, True)
        ]:
            issues = []
            review.source_findings(filename, oid, "fixture", data, issues)
            self.assertEqual(bool(issues), expected)


if __name__ == "__main__":
    unittest.main()
