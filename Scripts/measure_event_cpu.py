"""Compare two macOS app executables on the same temporary FSEvents stream."""

import argparse
from contextlib import ExitStack, contextmanager
import ctypes
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple

from measure_scan_memory import RusageV0
from test_api_smoke import read_reply


DIRECTORIES = 128
FILES_PER_DIRECTORY = 384
PHASES = (("startup", 0), ("idle", 0), ("light", 2), ("burst", 64), ("wide", 128),
          ("visibleModel", 64), ("settled", 0))


class RusageV4(RusageV0):
    """Darwin rusage_info_v4 extends the v0 prefix with per-process counters."""
    _fields_ = [(name, ctypes.c_uint64) for name in (
        "child_user_time", "child_system_time", "child_pkg_idle_wkups", "child_interrupt_wkups",
        "child_pageins", "child_elapsed_abstime", "diskio_bytesread", "diskio_byteswritten",
        "cpu_time_qos_default", "cpu_time_qos_maintenance", "cpu_time_qos_background",
        "cpu_time_qos_utility", "cpu_time_qos_legacy", "cpu_time_qos_user_initiated",
        "cpu_time_qos_user_interactive", "billed_system_time", "serviced_system_time",
        "logical_writes", "lifetime_max_phys_footprint", "instructions", "cycles",
        "billed_energy", "serviced_energy", "interval_max_phys_footprint", "runnable_time",
    )]


class Sample(NamedTuple):
    cpu_seconds: float
    footprint: int
    instructions: int


def process_meter():
    system = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    usage = system.proc_pid_rusage
    usage.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.POINTER(RusageV4))
    usage.restype = ctypes.c_int
    timebase = (ctypes.c_uint32 * 2)()
    if system.mach_timebase_info(ctypes.byref(timebase)) != 0:
        raise RuntimeError("Cannot read Mach clock timebase")
    seconds = timebase[0] / timebase[1] / 1e9

    def sample(process):
        values = RusageV4()
        if usage(process.pid, 4, ctypes.byref(values)) != 0:
            raise OSError(ctypes.get_errno(), "proc_pid_rusage")
        return Sample((values.user_time + values.system_time) * seconds, values.phys_footprint, values.instructions)

    return sample


def request(process, op, **fields):
    process.stdin.write(json.dumps(dict(op=op, **fields)).encode() + b"\n")
    process.stdin.flush()
    reply = read_reply(process)
    if not reply["ok"]:
        raise RuntimeError(f"Test API failed during {op}")
    return reply["result"]


@contextmanager
def monitor(binary, root, snapshot):
    with subprocess.Popen([binary, "--test-api", root, "--snapshot", snapshot],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
        try:
            yield process
            request(process, "quit")
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=45)
            except subprocess.TimeoutExpired:
                process.kill()
                raise
        if process.returncode:
            raise RuntimeError(f"Monitor exited with status {process.returncode}")


def check(processes, count, allocated, visible, previous=None):
    deadline = time.monotonic() + 40
    while True:
        states = {key: request(proc, "status") for key, proc in processes.items()}
        if all(s["monitoring"] and s["caughtUp"] and not s["partialScan"] and not s["issueCount"] and not s["incomplete"]
               and s["windowVisible"] == visible and s["records"] == count and s["allocatedBytes"] == allocated
               and (not previous or s["processedEventID"] > previous[key]) for key, s in states.items()):
            return {key: s["processedEventID"] for key, s in states.items()}
        if time.monotonic() >= deadline:
            raise RuntimeError("The monitors did not converge to the fixture's record count and allocation")
        time.sleep(0.25)


def measure(processes, sample, files, rate, seconds):
    # Keep API requests and the writer's CPU outside the app samples.
    initial = {key: sample(proc) for key, proc in processes.items()}
    peak = {key: reading.footprint for key, reading in initial.items()}
    start = time.monotonic()
    for second in range(seconds):
        for item in range(rate):
            index = (second * 37 + item * 53) % len(files)
            files[index].write_bytes(b"x" * (4096 * (2 + (index + second) % 5)))
            if rate == 2:
                time.sleep(max(0, start + second + (item + 1) / rate - time.monotonic()))
        time.sleep(max(0, start + second + 1 - time.monotonic()))
        current = {key: sample(proc) for key, proc in processes.items()}
        for key, reading in current.items():
            peak[key] = max(peak[key], reading.footprint)
    elapsed = time.monotonic() - start
    result = {}
    for key, reading in current.items():
        before = initial[key]
        result[key] = {
            "cpuPercent": round(100 * (reading.cpu_seconds - before.cpu_seconds) / elapsed, 4),
            "instructionsPerSecond": (round((reading.instructions - before.instructions) / elapsed)
                                      if reading.instructions and before.instructions else None),
            "sampledPeakFootprintBytes": peak[key],
        }
    return elapsed, result


def trial(root, cli, binaries, seconds, restart):
    snapshot = root.parent / "seed.shidx"
    scan = json.loads(subprocess.check_output([cli, "scan", root, "--workers", "1", "--output", snapshot]))
    count = 2 + DIRECTORIES * (FILES_PER_DIRECTORY + 1)  # root and fixture marker
    if scan["records"] != count or scan["issues"]:
        raise RuntimeError("Initial scan failed")
    files = [root / f"dir-{i:04d}" / "file-0001.txt" for i in range(DIRECTORIES)]

    def allocation():
        return sum(path.stat().st_blocks * 512 for path in files)

    unchanged = scan["totals"]["allocatedSize"] - allocation()
    sample = process_meter()
    with ExitStack() as stack:
        processes = {key: stack.enter_context(monitor(binary, root, snapshot)) for key, binary in binaries}
        visible = False
        for process in processes.values():
            request(process, "window", visible=False)
        cursors = check(processes, count, unchanged + allocation(), visible)
        for phase, rate in PHASES:
            if restart and phase == "idle":
                # Both apps now have a scheduling journal. Reload the saved
                # indexes before comparing their steady-state workloads.
                for process in processes.values():
                    request(process, "restart")
                cursors = check(processes, count, unchanged + allocation(), visible)
            if phase == "visibleModel":
                visible = True
                for process in processes.values():
                    request(process, "window", visible=True)
            elapsed, result = measure(processes, sample, files, rate, seconds)
            cursors = check(processes, count, unchanged + allocation(), visible, cursors if rate else None)
            print(json.dumps(dict(first=binaries[0][0], phase=phase, restartAfterStartup=restart,
                                  seconds=round(elapsed, 3), writes=rate * seconds,
                                  records=count, measurements=result, sameCursor=len(set(cursors.values())) == 1)),
                  flush=True)
        first, second = [request(proc, "rows", limit=1000) for proc in processes.values()]
        if (first["rows"] != second["rows"] or first["count"] != DIRECTORIES + 1
                or sum(row["allocatedBytes"] for row in first["rows"]) != unchanged + allocation()):
            raise RuntimeError("Directory rows differ after the workload")
    print(json.dumps(dict(first=binaries[0][0], verifiedRows=first["count"])), flush=True)


def compare(root, cli, binaries, seconds, restart=False):
    # Only called on the script's own generated fixture.
    files = [root / f"dir-{i:04d}" / "file-0001.txt" for i in range(DIRECTORIES)]
    original = files[0].read_bytes()
    for order in (binaries, binaries[::-1]):
        try:
            trial(root, cli, order, seconds, restart)
        finally:
            for path in files:
                path.write_bytes(original)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--cli", type=Path, default=Path(".build/release/space-helper"))
    parser.add_argument("--seconds", type=int, default=25, help="Duration per phase")
    parser.add_argument("--restart", action="store_true", help="Restart both monitors after the startup phase")
    args = parser.parse_args()
    if args.seconds < 1:
        parser.error("--seconds must be positive")
    for path in [args.baseline, args.candidate, args.cli]:
        if not path.is_file() or not os.access(path, os.X_OK):
            parser.error(f"Expected a built executable at {path}")
    binaries = [("baseline", args.baseline.resolve()), ("candidate", args.candidate.resolve())]
    with tempfile.TemporaryDirectory(prefix="space-helper-event-cpu-") as folder:
        root = Path(folder).resolve() / "files"
        subprocess.run([sys.executable, Path(__file__).with_name("generate_benchmark_fixture.py"), root,
                        "--directories", str(DIRECTORIES), "--files-per-directory", str(FILES_PER_DIRECTORY)],
                       check=True, stdout=subprocess.DEVNULL)
        compare(root, args.cli.resolve(), binaries, args.seconds, args.restart)


if __name__ == "__main__":
    main()
