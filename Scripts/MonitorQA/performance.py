"""Paired measurements, without UI painting. Use the same fixture and FSEvents writes."""
import json
import math
import statistics
import subprocess as sp
import sys
import time
from types import SimpleNamespace

from build import PROJECT
from session import client, query, require, wait_for
sys.path.insert(0, str(PROJECT / "Scripts"))
from measure_event_cpu import measure, process_meter  # noqa: E402


def stats(values):
    data = sorted(values)
    return dict(median=round(statistics.median(data), 3), p95=round(data[math.ceil(len(data)*0.95)-1], 3))


def timed(proc, op, **args):
    start = time.perf_counter_ns()
    reply = query(proc, op, **args)
    return reply, (time.perf_counter_ns() - start) / 1e6


def interactions(baseline, pilot, root):
    timings = {op: {"main": [], "pilot": []} for op in ("search", "open", "parent")}
    for i in range(34):
        text = f"file-{(i * 7) % 96 + 2:04d}.txt"
        folder = f"dir-{(i * 11) % 100:04d}"
        pairs = [
            ("search", ("search", dict(query=text, limit=200)), dict(query=text)),
            ("clear", ("search", dict(query="", limit=200)), {}),
            ("open", ("open", dict(path=folder, limit=200)), dict(path=str(root / folder))),
            ("parent", ("parent", dict(limit=200)), {}),
        ]
        for operation, (op, args), fields in pairs:
            if i % 2:
                b, t2 = timed(pilot, "read", **fields)
                a, t1 = timed(baseline, op, **args)
            else:
                a, t1 = timed(baseline, op, **args)
                b, t2 = timed(pilot, "read", **fields)
            require(len(a["rows"]) == len(b["entries"]), operation + " row count")
            if operation == "search":
                require(len(a["rows"]) == 100 and
                        {str(root / r["path"]): (r["allocatedBytes"], r["fileCount"]) for r in a["rows"]}
                        == {r["path"]: (r["size"]["bytes"], r["size"]["files"]) for r in b["entries"]}
                        and all(row["path"].endswith("/" + text) for row in a["rows"] + b["entries"]),
                        "search contents")
            else:
                rows = {str(root / r["path"]): r["allocatedBytes"] for r in a["rows"]}
                require(rows == {r["path"]: r["size"]["bytes"] for r in b["entries"]}, operation + " contents")
            if i >= 4 and operation in timings:
                timings[operation]["main"].append(t1)
                timings[operation]["pilot"].append(t2)
    return {k: {app: stats(v) for app, v in pair.items()} for k, pair in timings.items()}


def compare(trial, base, seconds=8, run=0):
    root = trial.work / f"fixture-{run}"
    sp.run([sys.executable, PROJECT / "Scripts/generate_benchmark_fixture.py", root,
            "--directories", "100", "--files-per-directory", "128"], check=True, stdout=sp.DEVNULL)
    products = base / ".build/release"
    scan = json.loads(sp.check_output([products / "space-helper", "scan", root]))
    require(scan["records"] == 12902 and scan["issues"] == 0, "fixture")
    files = [root / f"dir-{i:04d}" / "file-0001.txt" for i in range(100)]

    def allocation():
        return sum(file.stat().st_blocks * 512 for file in files)

    constant = scan["totals"]["allocatedSize"] - allocation()
    meters = process_meter()
    outcome = {"records": scan["records"], "secondsPerPhase": seconds}
    with client(products / "space-helper-app", "--test-api", root) as main, trial.driver() as pilot:
        first = query(pilot, "start", path=str(root))
        proc = SimpleNamespace(pid=first["process"])
        require(trial.pid() == proc.pid, "agent mismatch")
        query(main, "window", visible=False)

        def verify():
            total = constant + allocation()

            def correct():
                a = query(main, "status")
                b = query(pilot)
                return (a["records"] == scan["records"] and a["caughtUp"] and not a["issueCount"]
                        and not b["pending"] and not b["issues"] and b["process"] == proc.pid
                        and a["allocatedBytes"] == b["total"]["bytes"] == total
                        and b["total"]["files"] == 12801)
            wait_for(correct, "paired monitors did not converge")
        verify()
        time.sleep(3)
        for phase, rate in [("idle", 0), ("light", 2), ("burst", 64), ("settled", 0)]:
            _, data = measure(dict(main=main, monitor=proc, client=pilot), meters, files, rate, seconds)
            outcome[phase] = data
            verify()
            print(phase, data, flush=True)
        query(main, "window", visible=True)
        outcome["latencyMs"] = interactions(main, pilot, root)
        print("latencyMs", outcome["latencyMs"], flush=True)
        verify()
        query(pilot, "stop")
    return outcome
