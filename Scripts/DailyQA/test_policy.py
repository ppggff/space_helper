"""Offline tests for the machine-local policy builder. No service registration."""
from pathlib import Path
import errno
import hashlib
import importlib.util
import json
import struct
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch


scripts = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("local_policy", scripts / "package-restricted-local.py")
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)


def snapshot(paths):
    coverage = json.dumps({"retryPaths": paths}).encode()
    header = bytearray(128)
    header[:8] = b"SHIDX001"
    for offset, value in [(8, 6), (12, 128), (36, 1), (88, len(coverage))]:
        struct.pack_into("<I", header, offset, value)
    payload = b"/" + coverage
    header[96:] = hashlib.sha256(payload + header[:96]).digest()
    return header + payload


class PolicyTests(unittest.TestCase):
    def test_service_roots_require_pinned_account_and_safe_ancestors(self):
        cache = "/private/var/folders/zz/example/C"
        account = SimpleNamespace(pw_name="_trustd")
        overrides = {}
        def metadata(path):
            uid = 70 if str(path) in (cache, str(Path(cache).parent)) else 0
            st = dict(st_uid=uid, st_dev=1, st_mode=0o40700)
            st.update(overrides.get(str(path), {}))
            return SimpleNamespace(**st)
        with patch.object(Path, "lstat", metadata), patch.object(builder.pwd, "getpwuid", return_value=account):
            self.assertEqual(builder.service_owner(cache), ("_trustd", 70, 2))
            for path in (cache[:-1] + "T", cache + "/other", cache.replace("zz", "aa")):
                self.assertIsNone(builder.service_owner(path))
            for change in [dict(st_uid=71), dict(st_dev=2), dict(st_mode=0o40770), dict(st_mode=0o120700)]:
                overrides[cache] = change
                self.assertIsNone(builder.service_owner(cache))
            overrides.clear()
            account.pw_name = "_unknown"
            self.assertIsNone(builder.service_owner(cache))
            overrides["/private/var/db/coreml"] = dict(st_uid=71)
            self.assertIsNone(builder.service_owner("/private/var/db/coreml"))
            account.pw_name = "_coreml"
            self.assertEqual(builder.service_owner("/private/var/db/coreml"), ("_coreml", 71, 1))

    def test_service_roots_are_opt_in_and_ambiguous_caches_fail(self):
        paths = ["/private/var/folders/zz/a/C", "/private/var/folders/zz/b/C"]
        with tempfile.TemporaryDirectory() as folder:
            f = Path(folder) / "sample.shidx"
            f.write_bytes(snapshot(dict.fromkeys(paths, errno.EACCES)))
            with patch.object(builder, "trusted", return_value=False), \
                 patch.object(builder, "service_owner", return_value=("_trustd", 70, 2)):
                self.assertEqual(builder.policy(f), [])
                with self.assertRaisesRegex(ValueError, "ambiguous"):
                    builder.policy(f, service_owners={})

    def test_exclusions(self):
        for path in ["/Users/Guest", "/private/var", "/private/var/../var/audit",
                     "/private/var//audit", "/private/var/audit/", "/private/var/db/com.spacehelper.demo",
                     "/private/var/audit\n", "/tmp"]:
            self.assertFalse(builder.trusted(path))

    def test_only_trusted_denials_and_no_overlap(self):
        with tempfile.TemporaryDirectory() as folder:
            f = Path(folder) / "sample.shidx"
            data = snapshot({"/private/var/test/log": errno.EPERM, "/private/var/test": errno.EACCES,
                             "/private/var/other": errno.EIO, "/private/var/db": errno.EACCES,
                             "/private/var/audit": errno.EACCES, "/private/var/unsafe": errno.EPERM})
            f.write_bytes(data)
            with patch.object(builder, "trusted", side_effect=lambda path: not path.endswith("unsafe")):
                self.assertEqual(builder.policy(f), ["/private/var/test"])
                data[-1] ^= 1
                f.write_bytes(data)
                with self.assertRaisesRegex(ValueError, "invalid coverage snapshot"):
                    builder.policy(f)

    def test_local_names_are_data_and_ids_do_not_depend_on_order(self):
        with tempfile.TemporaryDirectory() as folder:
            f = Path(folder) / "MonitorProtocol.swift"
            src = (scripts.parent / "Sources/SpaceHelperProtocol/MonitorProtocol.swift").read_text()
            path = '/private/var/test"quoted'
            def generate(paths):
                f.write_text(src)
                builder.extend_protocol(f, paths)
                result = f.read_text()
                self.assertNotIn(path, result)
                return {line for line in result.splitlines() if "case local" in line}
            first = generate([path])
            self.assertEqual(len(first), 1)
            self.assertLess(first, generate(["/private/var/a", path]))


if __name__ == "__main__":
    unittest.main()
