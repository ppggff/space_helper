#!/usr/bin/env python3
"""Exercise the signed pilot over Mach XPC. No installer, daemon or sudo."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time

from monitor_service import read_agent

project = Path(__file__).resolve().parents[1]
identity = os.environ.get("SIGN_IDENTITY", "SpaceHelper Local Signing")
client_id = "com.spacehelper.MonitorPilot"
label = client_id + ".monitor"
domain = f"gui/{os.getuid()}"
service = domain + "/" + label
state = Path.home() / "Library/Application Support" / client_id
bundle = Path(os.environ.get("MONITOR_PILOT_DEST", project / "build/Space Helper Monitor Pilot.app"))
agent = bundle / read_agent(bundle, client_id)["BundleProgram"]
protocol = project / "Sources/SpaceHelperProtocol"


def loaded():
    return subprocess.run(["launchctl", "print", service], stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0


def smoke(tmp):
    if os.getuid() == 0 or loaded() or state.exists() or state.is_symlink():
        raise RuntimeError("Run as the current user before enabling the pilot. Existing state is never reused.")
    folder = tmp / "input"
    folder.mkdir()
    (folder / "first").write_bytes(b"1" * 4096)
    source = tmp / "Check.swift"
    source.write_text('''
import Foundation
@main struct Check {
    static func main() async {
        do { try await run() } catch { exit(2) }
    }
    static func run() async throws {
        let action = Request.Action(rawValue: CommandLine.arguments[1])!
        let value = try await Remote.perform(Request(action, path: action == .start ? "''' + str(folder) + '''" : ""))
        if value.error != nil { exit(3) }
        print(String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }
}
''')
    client = tmp / "read"
    subprocess.run(["swiftc", "-package-name", "PilotQA", *sorted(protocol.glob("*.swift")),
                    source, "-o", client], check=True)
    wrong = tmp / "wrong"
    shutil.copy(client, wrong)
    for binary, name in [(client, client_id), (wrong, client_id + ".wrong")]:
        subprocess.run(["codesign", "--force", "--options", "runtime", "--sign", identity,
                        "--timestamp=none", "--identifier", name, binary], check=True)
    job = tmp / "probe.plist"
    job.write_bytes(plistlib.dumps(dict(Label=label, ProgramArguments=[str(agent)], MachServices={label: True},
                                        StandardErrorPath=str(tmp / "agent.log"))))

    def query(action):
        return json.loads(subprocess.check_output([client, action], timeout=15))

    def await_count(count):
        for _ in range(40):
            result = query("read")
            if result["total"]["files"] == count:
                return result
            time.sleep(0.25)
        raise AssertionError("monitor did not catch up")

    state.mkdir(mode=0o700)
    started = False
    try:
        subprocess.run(["launchctl", "bootstrap", domain, job], check=True)
        started = True
        initial = query("start")
        assert initial["root"] == str(folder) and initial["total"]["files"] == 1
        # The start client has exited. Make a change before the next client exists.
        (folder / "second").write_bytes(b"2" * 16384)
        updated = await_count(2)
        assert updated["process"] == initial["process"]
        print("PASS: client exit, background write, new client, same monitor PID")
        denied = subprocess.run([wrong, "read"], timeout=12, capture_output=True)
        assert denied.returncode == 2 and not denied.stdout
        assert query("read")["process"] == initial["process"]
        print("PASS: mismatched signing identifier denied")
        assert query("stop")["root"] == ""
        assert list(state.glob("*.shidx")) and list(state.glob("*.activity.json"))
        assert query("start")["total"]["files"] == 2
        assert query("stop")["root"] == ""
        print("PASS: restart and restore")
    finally:
        if started:
            subprocess.run(["launchctl", "bootout", service], check=True)
            for _ in range(60):
                if not loaded():
                    break
                time.sleep(0.1)
            if loaded():
                raise RuntimeError("Pilot still active; preserving state")
        log = tmp / "agent.log"
        if log.exists():
            print(log.read_text()[-1200:])
        shutil.rmtree(state)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="monitor-pilot-", dir="/private/tmp") as directory:
        smoke(Path(directory))
