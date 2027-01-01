#!/usr/bin/env python3
"""Exercise the full desktop model and the user agent against a generated sandbox of files."""
from datetime import datetime
import json
import os
import plistlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import uuid

PROJECT = Path(__file__).resolve().parents[2]


def replace(path, before, after):
    text = path.read_text()
    if text.count(before) != 1:
        raise ValueError(f"Unexpected source in {path.name}: {before}")
    path.write_text(text.replace(before, after))


def dependencies(target):
    cache = PROJECT / ".build"
    scratch = target / ".build"
    scratch.mkdir()
    for name in ("checkouts", "artifacts", "repositories"):
        shutil.copytree(cache / name, scratch / name, symlinks=True)
    (scratch / "workspace-state.json").write_text(
        (cache / "workspace-state.json").read_text().replace(str(cache) + "/", str(scratch) + "/"))


def prepare(temp):
    for name in ("Sources", "Scripts", "Tests", "Resources"):
        shutil.copytree(PROJECT / name, temp / name)
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy(PROJECT / name, temp / name)
    dependencies(temp)
    name = "com.spacehelper.DailyQA." + uuid.uuid4().hex
    replace(temp / "Scripts/package_app.sh", "com.spacehelper.SpaceHelper.preview", name)
    app = temp / "Sources/SpaceHelperApp"
    shutil.copy(Path(__file__).with_name("Smoke.swift"), app / "DailySmoke.swift")
    with (app / "DailySmoke.swift").open("a") as file:
        file.write(f'\nlet qaRoot = "{temp}/sample"\n')
    replace(app / "AppEntry.swift", '        if CommandLine.arguments.dropFirst().first == "--test-api" {',
            '''        if CommandLine.arguments.dropFirst().first == "--daily-smoke" {
            await runDiagnostic { try await DailySmoke.run(CommandLine.arguments[2], settings: settingsURL) }
            return false
        }
        if CommandLine.arguments.dropFirst().first == "--test-api" {''')
    # Inject an isolated test double only in the generated tree. Never modify system privacy settings.
    replace(app / "DailyHost.swift", "private let restricted = RestrictedSampler()",
            '''private let restricted = RestrictedSampler { tree, reply in
            guard tree.path == qaRoot + "/second/denied" else { throw ServiceFailure.invalid }
            let marker = qaRoot + "/grow"
            if FileManager.default.fileExists(atPath: qaRoot + "/incomplete") {
                reply(.failure(.incomplete))
                return
            }
            if FileManager.default.fileExists(atPath: qaRoot + "/partial") {
                reply(.success(TreeSize(bytes: 65536, files: 2, partialGeneration: 1)))
                return
            }
            reply(.success(TreeSize(bytes: FileManager.default.fileExists(atPath: marker) ? 196608 : 131072, files: 4)))
        }''')
    replace(app / "DailyHost.swift", "access && DailyConnection.restrictedAvailable",
            'access && settingsURL.path.hasPrefix(qaRoot + "/")')
    replace(app / "DailyHost.swift", 'let host = DailyHost(settingsURL: settings)',
            '''guard settings.path.hasPrefix(qaRoot + "/") else { throw ServiceFailure.invalid }
        let host = DailyHost(settingsURL: settings, probe: { .init(status: .granted) },
                             mountedDisks: { DailySmoke.mounts() }, allowsDiskImages: true)''')
    replace(app / "DailyHost.swift", '        let latency = options?.fileEventLatencyMS',
            '''        guard active.allSatisfy({ [qaRoot + "/first", qaRoot + "/first/external", qaRoot + "/second", qaRoot + "/retry"].contains($0.path) }) else {
            throw ServiceFailure.invalid
        }
        let latency = options?.fileEventLatencyMS''')
    # Simulate a V1 agent that understands probe/drain but not the new queries.
    replace(app / "DailyHost.swift", "response.supportsDirectoryQueries = true\n            response.supportsQueryCancellation = true",
            """let marker = qaRoot + "/legacy-probe"
            if FileManager.default.fileExists(atPath: marker) {
                try FileManager.default.removeItem(atPath: marker)
                try String(getpid()).write(toFile: qaRoot + "/legacy-pid", atomically: true, encoding: .utf8)
            } else {
                response.supportsDirectoryQueries = true
                response.supportsQueryCancellation = true
            }""")
    replace(app / "DailyHost.swift", "output = try await host.handle(value)",
            """if value.op == .page, value.directory == qaRoot + "/first/peer-test" {
                    guard value.queryID != nil else { throw ServiceFailure.incompatible }
                    FileManager.default.createFile(atPath: qaRoot + "/peer-reading", contents: nil)
                    try await Task.sleep(for: .seconds(1.2))
                    output = DailyResponse(granted: true)
                } else {
                    if value.op == .page, value.directory == qaRoot + "/first/cancel-test" {
                        guard value.queryID != nil else { throw ServiceFailure.incompatible }
                        FileManager.default.createFile(atPath: qaRoot + "/reading", contents: nil)
                        do { try await Task.sleep(for: .seconds(8)) }
                        catch {
                            FileManager.default.createFile(atPath: qaRoot + "/cancelled", contents: nil)
                            throw error
                        }
                    }
                    output = try await host.handle(value)
                }""")
    return name


def run(temp, name):
    fixture = temp / "sample"
    state = fixture / "state"
    for directory in (state, fixture / "first/folder", fixture / "first/ignored", fixture / "second"):
        directory.mkdir(parents=True, exist_ok=True)
    for item in ["first/first.txt", "first/folder/needle.txt", "first/ignored/skipped.txt", "second/other.txt"]:
        (fixture / item).write_bytes(b"x" * 8192)
    denied = fixture / "second/denied"
    denied.mkdir()
    env = dict(os.environ, SPACE_HELPER_PREVIEW_DATA_DIR=str(state), SPACE_HELPER_DAILY_MONITOR="1",
               SPACE_HELPER_BUILD_DIR=str(temp / "output"))
    subprocess.run(["Scripts/package_app.sh"], check=True, cwd=temp, env=env)
    app = temp / "output/Space Helper.app"
    executable = app / "Contents/MacOS/space-helper-app"
    job = plistlib.loads((app / "Contents/Library/LaunchAgents" / (name + ".indexer.plist")).read_bytes())
    service = f"gui/{os.getuid()}/" + job["Label"]

    def call(action):
        output = subprocess.check_output([executable, "--daily-smoke", action], timeout=65, text=True)
        print(output, end="", flush=True)
        return [line for line in output.splitlines() if line.startswith("DAILY SESSION")]

    settings = state / "settings.json"

    def wait_for_disk_log(mount, expected, started, finished):
        # A client probe forces a refresh. Read the files before reconnecting
        # so a broken background poll cannot be rescued by the test client.
        deadline = time.monotonic() + 30
        while True:
            entries = []
            for log in (state / "DiskHistory").glob("*/connections.jsonl"):
                for line in log.read_bytes().splitlines(keepends=True):
                    if line.endswith(b"\n"):
                        entries.append((log, json.loads(line)))
            events = [entry["event"] for _, entry in entries]
            if events != expected[:len(events)]:
                raise RuntimeError("Unexpected disk history: " + repr(events))
            if events == expected:
                break
            if time.monotonic() >= deadline:
                raise RuntimeError("Missing disk event with the client closed: " + expected[-1])
            time.sleep(0.25)
        if len({log for log, _ in entries}) != 1 or any(
                entry["path"] != str(mount) or entry.get("name") != "External" or
                entry.get("since") or entry.get("isFirstSight") for _, entry in entries):
            raise RuntimeError("Unexpected disk identity or interruption in disk history")
        # hdiutil brackets the OS transition. The persisted timestamp has
        # whole-second precision and the service checks disks every ten seconds.
        observed = datetime.fromisoformat(entries[-1][1]["time"].replace("Z", "+00:00")).timestamp()
        if not int(started) <= observed <= finished + 10:
            raise RuntimeError("Disk event timestamp outside the polling window: " + expected[-1])
        print(f"DAILY PASS {expected[-1]} without client, {observed - finished:+.2f}s from hdiutil exit", flush=True)

    def external_disk():
        # No client runs while the agent discovers the disk and saves its first checkpoint.
        original = settings.read_bytes()
        image = fixture / "external.dmg"
        mount = fixture / "first/external"
        mount.mkdir()
        subprocess.run(["hdiutil", "create", "-size", "40m", "-fs", "APFS", "-volname", "External",
                        "-quiet", image], check=True)
        attaching = time.time()
        subprocess.run(["hdiutil", "attach", image, "-mountpoint", mount, "-nobrowse", "-quiet"], check=True)
        attached = time.time()
        try:
            if not mount.is_mount():
                raise RuntimeError("Expected the temporary disk to be mounted")
            (mount / "proof.dat").write_bytes(b"x" * 131072)
            deadline = time.monotonic() + 45
            while True:
                items = json.loads((state / "datasets.json").read_bytes())["datasets"]
                disk = next((item for item in items if item["mountPath"] == str(mount)), None)
                if disk and (state / "locations" / (disk["id"] + ".shidx")).is_file():
                    break
                if time.monotonic() >= deadline:
                    raise RuntimeError("Service did not index the mounted disk without the client")
                time.sleep(0.25)
            wait_for_disk_log(mount, ["connected"], attaching, attached)
            call("external")
        finally:
            detaching = time.time()
            if mount.is_mount():
                subprocess.run(["hdiutil", "detach", mount, "-quiet"], check=True)
        wait_for_disk_log(mount, ["connected", "disconnected"], detaching, time.time())
        call("disconnected")
        if settings.read_bytes() != original:
            raise RuntimeError("Service changed the user's disk choices")
        if mount.exists():
            mount.rmdir()

    def restricted(enabled):
        values = json.loads(settings.read_bytes())
        values["restrictedMonitoring"] = enabled
        tmp = state / "updated.json"
        tmp.write_text(json.dumps(values))
        tmp.replace(settings)

    try:
        denied.chmod(0)
        call("seed")
        values = json.loads(settings.read_bytes())
        values["diagnosticsEnabled"] = True
        settings.write_text(json.dumps(values))
        (fixture / "legacy-probe").touch()
        initial = call("attach")
        if not initial or initial[0].split()[2] == (fixture / "legacy-pid").read_text():
            raise RuntimeError("Incompatible agent was not replaced")
        print("DAILY PASS legacy agent handoff", flush=True)
        (fixture / "first/while-closed.txt").write_bytes(b"q" * 32768)
        time.sleep(12)
        current = call("verify")
        if not initial or current != initial:
            raise RuntimeError("the original monitoring session was replaced")
        # UI and service must not share a file offset, rotation or deletion.
        logs = state / "Diagnostics"
        for prefix in ("ui-monitor-", "monitor-"):
            records = [json.loads(line) for log in logs.glob(prefix + "*.jsonl")
                       for line in log.read_bytes().splitlines() if line]
            if not records or (prefix == "monitor-" and any(row["category"] == "ui_content" for row in records)):
                raise RuntimeError("Unexpected log ownership: " + prefix)
        print("DAILY PASS log ownership", flush=True)
        external_disk()
        restricted(True)
        call("restricted")
        (fixture / "grow").touch()
        call("growth")
        (fixture / "partial").touch()
        call("partial")
        (fixture / "incomplete").touch()
        call("incomplete")
        restricted(False)
        call("disabled")
        previous = settings.read_bytes()
        values = json.loads(previous)
        values["locations"].append(dict(id=str(uuid.uuid4()), path=str(fixture / "retry"),
                                        kind="customDirectory", isEnabled=True, excludedPaths=[]))
        tmp = state / "retry.json"
        tmp.write_text(json.dumps(values))
        tmp.replace(settings)
        call("retry")
        tmp.write_bytes(previous)
        tmp.replace(settings)
        call("drain")
        call("local")
    finally:
        denied.chmod(0o700)
        call("clean")
        if subprocess.run(["launchctl", "print", service], capture_output=True).returncode == 0:
            raise RuntimeError("QA service is still registered")


if __name__ == "__main__":
    (PROJECT / "build").mkdir(exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix="daily-qa.", dir=PROJECT / "build"))
    try:
        run(directory, prepare(directory))
    except Exception:
        print("Preserved QA workspace for diagnosis:", directory)
        raise
    else:
        shutil.rmtree(directory)
