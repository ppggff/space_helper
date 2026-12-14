"""Shared launch configuration for the signed app and the isolated upgrade test."""
import hashlib
from pathlib import Path
import plistlib
import sys


def write_job(bundle, identifier, role):
    mach = identifier + "." + role
    category = "LaunchDaemons" if role == "privileged" else "LaunchAgents"
    directory = "Contents/MacOS" if role == "indexer" else "Contents/Library/Helpers"
    executable = bundle / directory / ("space-helper-" + role)
    job = dict(Label=mach, MachServices={mach: True}, AssociatedBundleIdentifiers=[identifier], ExitTimeOut=60)
    if role in ("monitor", "indexer"):
        # A changed launch executable needs its own system job registration.
        # Keep the signed identifier, XPC address and plist filename stable.
        revision = hashlib.sha256(executable.read_bytes()).hexdigest()[:16]
        job.update(Label=f"{mach}.r{revision}", RunAtLoad=True, KeepAlive={"SuccessfulExit": False})
        executable = executable.rename(executable.with_name(executable.name + "-" + revision))
    elif role == "privileged" and identifier == "com.spacehelper.SpaceHelper":
        # Keep the name shown for approval stable. A replacement binary needs
        # a fresh launch constraint, with the old job removed before updating.
        revision = hashlib.sha256(executable.read_bytes()).hexdigest()[:16]
        job.update(Label=f"{mach}.r{revision}")
    job["BundleProgram"] = str(executable.relative_to(bundle))
    plist = bundle / "Contents/Library" / category / (mach + ".plist")
    plist.parent.mkdir(parents=True, exist_ok=True)
    plist.write_bytes(plistlib.dumps(job))
    return job


def read_agent(bundle, identifier):
    plist = bundle / "Contents/Library/LaunchAgents" / (identifier + ".monitor.plist")
    return plistlib.loads(plist.read_bytes())


if __name__ == "__main__":
    write_job(Path(sys.argv[1]), sys.argv[2], sys.argv[3])
