"""Exercise the headless app model with real file changes. Pass a built app executable."""

import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile


def read_reply(process):
    if not select.select([process.stdout], [], [], 30)[0]:
        raise TimeoutError("No test API reply within 30 seconds")
    line = process.stdout.readline()
    if not line:
        raise RuntimeError(f"Test API closed stdout (exit {process.poll()})")
    return json.loads(line)


def smoke(binary, root):
    folder = root / "folder"
    folder.mkdir()
    (folder / "needle.txt").write_bytes(b"needle")
    (root / "a.txt").write_bytes(b"a")
    with subprocess.Popen(
        [binary, "--test-api", str(root), "--history-poll-max-seconds", "15"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as process:
        def request(op, **fields):
            process.stdin.write(json.dumps(dict(op=op, **fields)).encode() + b"\n")
            process.stdin.flush()
            return read_reply(process)

        def run(op, **fields):
            reply = request(op, **fields)
            assert reply["ok"], reply
            return reply["result"]

        def paths(result):
            return [row["path"] for row in result["rows"]]

        try:
            initial = run("status")
            assert initial["records"] == 4 and initial["historyPollMaxSeconds"] == 15, initial
            assert paths(run("sort", field="name")) == ["a.txt", "folder"]
            assert paths(run("rows", offset=1, limit=1)) == ["folder"]
            assert not request("search", query="missing", limit=0)["ok"]
            assert run("rows")["query"] == ""
            assert paths(run("search", query="ndle.xt")) == []
            assert paths(run("search", query="ndle.xt", fuzzy=True)) == ["folder/needle.txt"]
            assert paths(run("search", query="ndle.xt")) == []
            assert paths(run("search", query="needle")) == ["folder/needle.txt"]
            assert paths(run("search", query="needle folder")) == ["folder/needle.txt"]
            assert paths(run("search", query="folder needle")) == ["folder/needle.txt"]
            assert paths(run("search", query="folder/")) == ["folder/needle.txt"]
            match = run("search", query="folder/=needle ndle", fuzzy=True)["rows"][0]
            assert match["nameHighlights"] == [[0, 6]] and match["parentHighlights"] == [[0, 6]], match
            assert run("open", path="folder/needle.txt")["directory"] == "folder"
            assert paths(run("search", query="a.txt", scope="directory")) == []
            assert paths(run("search", query="a.txt", scope="location")) == ["a.txt"]
            assert run("search", query="", scope="directory")["directory"] == "folder"
            assert run("parent")["directory"] == "."
            assert paths(run("open", path="folder")) == ["folder/needle.txt"]
            assert not request("waitForRow", path="folder/missing", timeoutMs=0)["ok"]
            process.stdin.write(b"invalid-json\n")
            process.stdin.flush()
            assert not read_reply(process)["ok"]
            assert not request("unknown")["ok"]
            assert not request("changes", interval="session")["ok"]

            src, dst = folder / "live.dat", folder / "renamed.dat"
            src.write_bytes(os.urandom(8192))
            assert "folder/live.dat" in paths(run("waitForRow", path="folder/live.dat"))
            changes = run("changes", interval="fiveMinutes")
            assert changes["rootSessionDeltaBytes"] > 0 and changes["rootNetBytesPerSecond"] > 0, changes
            assert any(row["path"] == "folder/live.dat" and row["deltaBytes"] > 0 for row in changes["rows"])
            src.rename(dst)
            run("waitForRow", path="folder/renamed.dat")
            run("waitForRow", path="folder/live.dat", present=False)
            assert not run("window", visible=False)["windowVisible"]
            assert not request("rows")["ok"]
            dst.unlink()
            assert run("window", visible=True)["windowVisible"]
            run("waitForRow", path="folder/renamed.dat", present=False)
            assert run("changes", interval="fiveMinutes")["rootSessionDeltaBytes"] == 0
            assert not request("restart", historyPollMaxSeconds=0)["ok"]
            assert run("status")["historyPollMaxSeconds"] == 15
            assert run("restart", historyPollMaxSeconds=3)["historyPollMaxSeconds"] == 3
            run("quit")
            assert process.wait(timeout=10) == 0
        finally:
            if process.poll() is None:
                process.stdin.close()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()


if __name__ == "__main__":
    executable = Path(sys.argv[1] if len(sys.argv) > 1 else ".build/release/space-helper-app").resolve()
    with tempfile.TemporaryDirectory(prefix="space-helper-api-fixture-") as directory:
        smoke(executable, Path(directory))
        eof = subprocess.run([executable, "--test-api", directory], input=b"", capture_output=True, timeout=30)
        assert eof.returncode == 0 and not eof.stdout, eof.stderr
        missing = subprocess.run([executable, "--test-api", directory + "/absent"], capture_output=True, timeout=10)
        assert missing.returncode != 0 and not missing.stdout
        if os.geteuid() != 0:
            denied = Path(directory) / "denied"
            denied.mkdir(mode=0o000)
            try:
                coverage = subprocess.run([executable, "--test-api", directory], input=b'{"op":"status"}\n',
                                          capture_output=True, check=True, timeout=30)
                status = json.loads(coverage.stdout)["result"]
                assert status["incomplete"] and status["permissionIssueCount"] == 1, status
            finally:
                denied.chmod(0o700)
    print("PASS test API search, browsing, sorting, live changes, errors, EOF and quit")
