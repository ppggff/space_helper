"""Sample RSS and physical footprint during a fresh scan or a headless watch."""

import argparse
import ctypes
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


class RusageV0(ctypes.Structure):
    """Darwin rusage_info_v0 from sys/resource.h."""
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64)
        for name in ("user_time", "system_time", "pkg_idle_wkups", "interrupt_wkups",
                     "pageins", "wired_size", "resident_size", "phys_footprint",
                     "proc_start_abstime", "proc_exit_abstime")
    ]


def measure(binary, root, workers, settle, temp_parent, exclusions):
    usage = ctypes.CDLL("/usr/lib/libSystem.B.dylib").proc_pid_rusage
    usage.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.POINTER(RusageV0))
    usage.restype = ctypes.c_int
    with tempfile.TemporaryDirectory(prefix="space-helper-mem-", dir=temp_parent) as folder:
        work = Path(folder).resolve()
        diagnostics = work / "diagnostics.jsonl"
        mode = "watch" if settle is not None else "scan"
        command = [binary, mode, root, "--diagnostics", diagnostics]
        for path in [work, *exclusions]:
            command.extend(["--exclude", path])
        if mode == "watch":
            command.extend(["--snapshot", work / "index.shidx", "--duration", str(settle + 15)])
        else:
            command.extend(["--workers", str(workers)])

        marks, samples = {}, []
        event_offset = 0
        started = time.monotonic()
        with (work / "stdout").open("wb") as stdout, (work / "stderr").open("wb") as stderr:
            with subprocess.Popen(command, stdout=stdout, stderr=stderr) as proc:
                while True:
                    elapsed = time.monotonic() - started
                    values = RusageV0()
                    point = None
                    if usage(proc.pid, 0, ctypes.byref(values)) == 0 and values.resident_size and values.phys_footprint:
                        point = {
                            "seconds": elapsed,
                            "rssBytes": values.resident_size,
                            "footprintBytes": values.phys_footprint,
                        }
                        samples.append(point)
                    if diagnostics.exists():
                        with diagnostics.open("rb") as events:
                            events.seek(event_offset)
                            for line in events:
                                if not line.endswith(b"\n"):
                                    break
                                event_offset += len(line)
                                event = json.loads(line)
                                category, details = event["category"], event.get("details", {})
                                if category in ("scan", "initial_scan"):
                                    marks.setdefault("scanFinished", (elapsed, point, event))
                                elif category == "save" and details.get("format") == "full" and details.get("installed") == "true":
                                    marks.setdefault("mapped", (elapsed, point, event))
                    pid, status, metrics = os.wait4(proc.pid, os.WNOHANG)
                    if pid:
                        proc.returncode = os.waitstatus_to_exitcode(status)
                        break
                    time.sleep(0.10)
        if proc.returncode != 0:
            raise RuntimeError((work / "stderr").read_text())

        if "scanFinished" not in marks or not samples:
            raise RuntimeError("Scan completion or process memory samples were unavailable")
        finished, built, built_event = marks["scanFinished"]
        scan_samples = [sample for sample in samples if sample["seconds"] <= finished]
        phases = {
            "scanPeak": {field: max(sample[field] for sample in scan_samples)
                         for field in ("rssBytes", "footprintBytes")},
            "atScanFinished": built,
        }
        if settle is not None:
            if "mapped" not in marks:
                raise RuntimeError("The watch did not publish a mapped snapshot")
            mapped, point, _ = marks["mapped"]
            phases["atRemap"] = point
            phases["afterRemapWait"] = next((sample for sample in samples if sample["seconds"] >= mapped + settle), None)
            if phases["afterRemapWait"] is None:
                raise RuntimeError("The watch ended before the requested post-remap sample")
            phases["savePeak"] = {
                field: max(sample[field] for sample in samples if finished <= sample["seconds"] <= mapped)
                for field in ("rssBytes", "footprintBytes")
            }
        stdout = (work / "stdout").read_text().lstrip()
        summary, _ = json.JSONDecoder().raw_decode(stdout)
        return {
            "root": root, "mode": mode, "sampleIntervalSeconds": 0.1,
            "waitAfterRemapSeconds": settle, "workers": workers if mode == "scan" else None,
            "processSeconds": elapsed, "cpuSeconds": metrics.ru_utime + metrics.ru_stime,
            "lifetimePeakRSSBytes": metrics.ru_maxrss,
            "scanEvent": built_event, "summary": summary, "phases": phases, "samples": samples,
        }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=lambda path: Path(path).resolve())
    parser.add_argument("root", type=lambda path: str(Path(path).resolve()))
    parser.add_argument("--workers", type=int, choices=range(1, 17), default=4, help="Scan mode only")
    parser.add_argument("--watch", action="store_true")
    parser.add_argument("--settle", type=float, default=60)
    parser.add_argument("--temp-parent", type=Path)
    parser.add_argument("--exclude", action="append", default=[])
    args = parser.parse_args()
    if args.settle < 0:
        parser.error("--settle must be nonnegative")
    print(json.dumps(measure(args.binary, args.root, args.workers,
                             args.settle if args.watch else None, args.temp_parent, args.exclude), indent=2))
