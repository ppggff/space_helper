#!/usr/bin/env python3
"""Exercise the full desktop model and the user agent against a generated sandbox of files."""
import json
import os
import plistlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import uuid

PROJECT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(PROJECT / "Scripts/MonitorQA"))
from build import dependencies, replace  # noqa: E402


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
    replace(temp / "Sources/SpaceHelperProtocol/MonitorProtocol.swift", '"/private/var/audit"',
            f'"{temp}/sample/second/denied"')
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
        let host = DailyHost(settingsURL: settings, probe: { .granted })''')
    replace(app / "DailyHost.swift", '        let latency = options?.fileEventLatencyMS',
            '''        guard active.allSatisfy({ [qaRoot + "/first", qaRoot + "/second", qaRoot + "/retry"].contains($0.path) }) else {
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
    directory = Path(tempfile.mkdtemp(prefix="daily-qa.", dir=PROJECT / "build"))
    try:
        run(directory, prepare(directory))
    except Exception:
        print("Preserved QA workspace for diagnosis:", directory)
        raise
    else:
        shutil.rmtree(directory)
