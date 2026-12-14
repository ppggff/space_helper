"""Exercise UI-only replacement, an engine hand-off, and loss of the user agent."""
from concurrent.futures import ThreadPoolExecutor
import subprocess as sp
import time

from session import query, require, send, wait_for


def summarize(report):
    return {key: report.get(key) for key in ("engineBuild", "recoveryCount", "restoredIndex", "historyGap",
                                            "hourlyBytes", "sessionBytes", "bytesPerSecond", "total")}


def expected(root):
    return {str(file): file.stat().st_blocks * 512 for file in root.iterdir() if file.is_file()}


def settled(proc, root, timeout=20):
    files = expected(root)
    target = {"bytes": sum(files.values()), "files": len(files)}
    last = {}

    def check():
        nonlocal last
        last = query(proc)
        if (last["total"] == target and not last["pending"] and not last["issues"]
                and {row["path"]: row["size"]["bytes"] for row in last["entries"]} == files):
            return last
        return None

    try:
        return wait_for(check, "file-level reconciliation", timeout)
    except TimeoutError:
        print("Expected", target, "got", summarize(last), flush=True)
        raise


def write(file, blocks=1):
    file.write_bytes(b"a" * (4096 * blocks))


def modify(root, start, count):
    for i in range(start, start + count):
        write(root / f"added-{i}", i % 3 + 2)
        write(root / f"change-{i}", i % 5 + 3)
        (root / f"remove-{i}").unlink()
        time.sleep(0.08)


def checkpoint(proc):
    value = query(proc, "checkpoint")
    require(value["checkpointCursor"] == value["cursor"] and value["cursor"] > 0, "checkpoint not committed")
    return value


def lifecycle(t, pid):
    root = t.work / "live"
    root.mkdir()
    for i in range(36):
        write(root / f"remove-{i}")
        write(root / f"change-{i}")
    with t.driver() as old:
        start = send(old, "start", path=str(root))
        require(start["build"] == 1 and start["result"]["process"] == pid, "wrong initial client or agent")
        first = settled(old, root)
        time.sleep(1.1)
        write(root / "before-swap", 5)
        settled(old, root)
        before = checkpoint(old)
        require(before["sessionBytes"] > 0 and before["bytesPerSecond"] > 0 and before["recentTrend"],
                "no live baseline")
    print("V1 detached", summarize(before), flush=True)
    # Ensure that the first complete second bucket predates the first disconnected write.
    time.sleep(1.1)
    with ThreadPoolExecutor(max_workers=1) as pool:
        writes = pool.submit(modify, root, 0, 24)
        time.sleep(0.55)
        t.install(2)
        time.sleep(0.55)
        writes.result()
    mark = time.monotonic()
    with t.driver() as new:
        attached = send(new)
        reconnect = round((time.monotonic() - mark) * 1000, 2)
        require(attached["build"] == 2, "new client did not launch")
        after = settled(new, root)
        print("V2 reconnected", reconnect, "ms", summarize(after), flush=True)
        require(query(new, "registration")["enabled"], "registration lost after UI swap")
        for key in ("process", "session", "engineBuild", "recoveryCount", "restoredIndex"):
            require(before[key] == after[key] == attached["result"][key], "UI swap changed " + key)
        require(t.pid() == pid and after["cursor"] > before["cursor"], "agent or cursor did not survive")
        delta = after["total"]["bytes"] - first["total"]["bytes"]
        require(after["sessionBytes"] == after["hourlyBytes"] == delta, "missing live changes")
        require(not after["historyGap"] and after["bytesPerSecond"] > 0, "discontinuous activity")
        require(before["recentTrend"].items() <= after["recentTrend"].items()
                and sum(after["recentTrend"].values()) == delta, "missing second buckets")
        frozen = checkpoint(new)
    result = dict(runAtLoad=True, uiSwap=dict(reconnectMs=reconnect, samePID=True, sameSession=True,
                  sameRecoveryCount=True, operations=72, cursorAdvanced=True, trendPreserved=True,
                  before=summarize(before), after=summarize(after)))
    # Stop the old writer with intent preserved. Changes in the outage are replayed.
    t.disable()
    modify(root, 24, 6)
    t.install(3)
    next_pid = t.enable()
    require(next_pid != pid, "old agent still active")
    with t.driver() as new:
        moved = settled(new, root)
        print("V3 engine replacement", summarize(moved), flush=True)
        require(moved["engineBuild"] == 2 and moved["restoredIndex"] and moved["process"] == next_pid
                and moved["session"] != before["session"] and moved["cursor"] >= frozen["cursor"],
                "wrong replacement engine or snapshot")
        require(moved["historyGap"] and moved["hourlyBytes"] == moved["total"]["bytes"] - first["total"]["bytes"],
                "history not restored")
        require(moved["bytesPerSecond"] == 0 and not moved["recoveryCount"], "replay counted as live or rescan")
        result["engineUpgrade"] = summarize(moved)
        checkpoint(new)
        write(root / "after-checkpoint", 6)
        settled(new, root)
        # Scoped to the random non-root QA label. Never send a signal to a PID from a reply.
        require(t.pid() == next_pid, "wrong job")
        sp.run(["launchctl", "kill", "SIGKILL", t.service], check=True)
        wait_for(lambda: t.pid() != next_pid, "original process termination")
        modify(root, 30, 6)
        def restarted():
            current = t.pid()
            return current if current and current != next_pid else None

        restart = wait_for(restarted, "automatic restart without requesting XPC")
        recovered = settled(new, root)
        print("Crash restart", summarize(recovered), flush=True)
        require(recovered["process"] == restart and recovered["restoredIndex"] and
                recovered["session"] != moved["session"], "automatic crash restore failed")
        require(recovered["hourlyBytes"] == recovered["total"]["bytes"] - first["total"]["bytes"],
                "history incorrect after crash")
        result["crash"] = summarize(recovered)
        checkpoint(new)
    # Rehearse the rollback while both versions still use the same index and history formats.
    t.disable()
    t.install(3)  # Atomic exchange retained V2 in the V3 staging slot.
    rollback_pid = t.enable()
    with t.driver() as previous:
        restored = settled(previous, root)
        require(restored["engineBuild"] == 1 and restored["restoredIndex"] and restored["process"] == rollback_pid
                and restored["hourlyBytes"] == recovered["hourlyBytes"], "rollback mismatch")
        result["rollback"] = summarize(restored)
        print("V2 rollback", result["rollback"], flush=True)
        require(query(previous, "stop")["root"] == "", "explicit stop failed")
    t.disable()
    t.enable()
    require(t.once()["root"] == "", "stop intent was ignored")
    result["stoppedAfterReload"] = True
    return result
