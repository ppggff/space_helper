#!/usr/bin/env python3
"""Audit the former fixed policy against an offline snapshot.

For comparison with builds through 131 only. New daily builds use runtime
discovery, so a static directory list cannot constrain the daily service.
"""
import base64
import errno
import hashlib
import json
import os
import pwd
import re
from pathlib import Path
import stat

PROJECT = Path(__file__).resolve().parents[1]
DEFAULTS = {"/private/var/audit", "/private/var/db/diagnostics"}
SYSTEM_PREFIXES = ("/private/var/", "/Library/", "/System/Library/", "/usr/")
STORAGE = "/private/var/db/com.spacehelper."


# Historical owner list for the offline comparison.
# Do not infer trust from uid ranges or enumerate every service account.
SERVICE_FOLDERS = {
    "/Library/Application Support/Apple/AssetCache/Data": ("_assetcache", 2),
    "/private/var/db/coreml": ("_coreml", 1),
    "/private/var/ma": ("_mobileasset", 1),
    "/private/var/db/modelmanagerd": ("_modelmanagerd", 1),
    "/private/var/db/oah": ("_oahd", 1),
}
CACHE_ACCOUNTS = frozenset("""
    _accessoryupdater _analyticsd _appinstalld _appleevents _applepay _appstore _assetcache
    _audiomxd _biome _captiveagent _cmiodalassistants _coreaudiod _cvmsroot _diagnosticservicesd
    _diskimagesiod _fpsd _gamecontrollerd _installcoordinationd _locationd _lp _mdnsresponder
    _mds_stores _nearbyd _neuralengine _networkd _nsurlsessiond _reportmemoryexception
    _rmd _securityagent _softwareupdate _spotlight _trustd _usbmuxd _windowserver
""".split())


def service_owner(path):
    rule = SERVICE_FOLDERS.get(path)
    cache = re.fullmatch(r"/private/var/folders/zz/[a-zA-Z0-9_-]+/C", path)
    if not rule and not cache:
        return None
    # Validate parents before inspecting the service-owned portion.
    components = path.split("/")[1:]
    depth = rule[1] if rule else 2
    current = Path("/")
    device = current.lstat().st_dev
    name = uid = None
    try:
        for i, component in enumerate(components):
            current /= component
            st = current.lstat()
            if not stat.S_ISDIR(st.st_mode) or st.st_dev != device or st.st_mode & 0o022:
                return None
            if i == len(components) - depth:
                uid = st.st_uid
                name = pwd.getpwuid(uid).pw_name
                if not uid or (rule and name != rule[0]) or (cache and name not in CACHE_ACCOUNTS):
                    return None
            if st.st_uid != (uid or 0):
                return None
    except (OSError, KeyError):
        return None
    return name, uid, depth


def trusted(path):
    if (not path.startswith(SYSTEM_PREFIXES) or path.lower().startswith(STORAGE)
            or any(part in ("", ".", "..") for part in path.split("/")[1:])
            or len(path.encode()) >= 1024 or any(ord(c) < 32 for c in path)):
        return False
    device = os.lstat("/").st_dev
    current = Path("/")
    try:
        for component in path.split("/")[1:]:
            current /= component
            st = current.lstat()
            if not stat.S_ISDIR(st.st_mode) or st.st_dev != device or st.st_uid != 0 or st.st_mode & 0o022:
                return False
    except OSError:
        return False
    return True


def policy(snapshot, *, service_owners=None):
    # Check the v6 snapshot digest before using its coverage metadata.
    with snapshot.open("rb") as stream:
        header = stream.read(128)
        def u32(offset):
            return int.from_bytes(header[offset:offset + 4], "little")
        size = u32(12)
        length = u32(88)
        if (header[:8] != b"SHIDX001" or u32(8) != 6 or size != 128
                or not 0 < length <= 16 * 1024 * 1024):
            raise ValueError("unsupported coverage header")
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
        digest.update(header[:96])
        if digest.digest() != header[96:]:
            raise ValueError("invalid coverage snapshot")
        stream.seek(size + u32(36) + u32(48))
        coverage = json.loads(stream.read(length))
    candidates = {path for path, code in coverage["retryPaths"].items()
                  if code in (errno.EACCES, errno.EPERM) and trusted(path)}
    if service_owners is not None:
        for path, code in coverage["retryPaths"].items():
            if code in (errno.EACCES, errno.EPERM) and (owner := service_owner(path)):
                service_owners[path] = owner
        caches = [v[0] for p, v in service_owners.items() if p not in SERVICE_FOLDERS]
        if len(caches) != len(set(caches)):
            raise ValueError("ambiguous service cache ownership")
        candidates.update(service_owners)
    paths = set(DEFAULTS)
    for path in sorted(candidates, key=lambda p: (len(p), p)):
        if any(x == path or path.startswith(x + "/") or x.startswith(path + "/") for x in paths):
            continue
        paths.add(path)
    if service_owners and not service_owners.keys() <= paths:
        raise ValueError("overlapping service roots")
    if len(paths) > 256:
        raise ValueError("review the unusually large set of restricted locations")
    return sorted(paths - DEFAULTS)


def extend_protocol(target, paths, service_owners=None):
    # A stable ID cannot be reassigned just because the next build adds a path.
    declarations, cases, accounts = [], [], []
    for path in paths:
        key = hashlib.sha256(path.encode()).hexdigest()[:15]
        if service_owners and path in service_owners:
            name, uid, depth = service_owners[path]
            accounts.append(f'        case .local{key}: return ("{name}", {uid}, {depth})')
        encoded = base64.b64encode(path.encode()).decode()
        declarations.append(f"    case local{key} = 0x1{key}")
        cases.append(f'        case .local{key}: String(decoding: Data(base64Encoded: "{encoded}")!, as: UTF8.self)')
    source = target.read_text()
    for anchor, lines in [("    case audit = 1, diagnostics = 2", declarations),
                          ('        case .diagnostics: "/private/var/db/diagnostics"', cases)]:
        if source.count(anchor) != 1:
            raise ValueError("unexpected protocol layout")
        source = source.replace(anchor, "\n".join([anchor, *lines]))
    marker = "        // LOCAL_SERVICE_OWNERS"
    if source.count(marker) != 1:
        raise ValueError("missing ownership rules")
    target.write_text(source.replace(marker, "\n".join(accounts)))


def main():
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("--check-only", action="store_true")
    parser.add_argument("--service-caches", action="store_true", help="Include verified service-owned cache roots")
    args = parser.parse_args()
    owners = {} if args.service_caches else None
    paths = policy(args.snapshot, service_owners=owners)
    if owners is not None:
        print("Service-owned entries:", len(owners), flush=True)
    print("Local policy entries:", len(paths) + len(DEFAULTS), flush=True)
    if not args.check_only:
        parser.error("Static policy builds retired. Use --check-only for offline comparison. "
                     "See docs/DAILY_MONITOR.md for dynamic builds.")


if __name__ == "__main__":
    main()
