#!/usr/bin/env python3
"""Run every test in an optimized build, split over several processes.

The build stays in .build/tests, apart from the products that packaging uses.
Pass --debug for an unoptimized build, or --filter to select tests by name.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent.parent
# macOS can omit a file event, without reporting a loss, while the other tests
# write thousands of files. Tests that wait for one real event run afterwards,
# including the delivery probes that deliberately disconnect a live stream.
# Disk Arbitration is shared by all test processes. Concurrent image suites
# can make hdiutil return EBUSY even for different temporary mount points.
RUN_ALONE = re.compile(
    r"/testReal|\.(?:DeliveryCheckTests|DiskInclusionTests|MergedDiskTests|OtherDiskTests|RootAvailabilityTests|UnmountRequestTests)/"
)
RESULT = re.compile(r"Test Case '-\[(\S+) (\S+)\]' (passed|failed|skipped) \(([\d.]+) seconds\)")


def split(names, count):
    """Spread neighbouring tests, which often share their cost, over the groups."""
    return [group for group in (names[i::count] for i in range(count)) if group]


def run(job):
    bundle, tests, log = job
    with log.open("w") as output:
        code = subprocess.run(["xcrun", "xctest", "-XCTest", ",".join(tests), bundle],
                              cwd=ROOT, stdout=output, stderr=subprocess.STDOUT).returncode
    text = log.read_text(errors="replace")
    results = {f"{suite}/{name}": (state, float(seconds)) for suite, name, state, seconds in RESULT.findall(text)}
    errors = [line for line in text.splitlines() if ": error: " in line or "Fatal error" in line]
    # A crash leaves the tests after it without a result.
    return code, results, [test for test in tests if test not in results], errors, log


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--debug", action="store_true")
    parser.add_argument("--filter", default="", metavar="REGEX")
    parser.add_argument("--jobs", type=int, default=min(6, os.cpu_count() or 1))
    options = parser.parse_args()
    if options.jobs < 1:
        parser.error("--jobs must be at least 1")

    configuration = "debug" if options.debug else "release"
    build = ROOT / ".build/tests"
    flags = ["-c", configuration, "--scratch-path", str(build), "-Xswiftc", "-enable-testing"]
    started = time.monotonic()
    if subprocess.run(["swift", "build", "--build-tests", *flags], cwd=ROOT).returncode:
        return 1
    built = time.monotonic()
    listing = subprocess.run(["swift", "test", "list", "--skip-build", *flags], cwd=ROOT,
                             check=True, stdout=subprocess.PIPE, text=True).stdout
    listed = [line for line in listing.splitlines() if line.strip()]
    unknown = [line for line in listed if not re.fullmatch(r"\w+\.\w+/\w+", line)]
    if unknown:
        print("Cannot run these entries:\n" + "\n".join(unknown[:20]), file=sys.stderr)
        return 1
    names = sorted(name for name in listed if re.search(options.filter, name))
    if not names:
        print("No matching tests", file=sys.stderr)
        return 1

    products = build / configuration
    targets = sorted({name.split(".")[0] for name in names})
    missing = [target for target in targets if not (products / f"{target}.xctest").exists()]
    if missing:
        print(f"No test bundle for {', '.join(missing)}. This toolchain needs `swift test`.", file=sys.stderr)
        return 1

    logs = build / "logs"
    logs.mkdir(parents=True, exist_ok=True)
    for old in logs.glob("*.txt"):
        old.unlink()
    jobs, alone = [], []
    for target in targets:
        tests = [name for name in names if name.startswith(target + ".")]
        bundle = str(products / f"{target}.xctest")
        real = [name for name in tests if RUN_ALONE.search(name)]
        if real:
            alone.append((bundle, real, logs / f"{target}-real.txt"))
            tests = [name for name in tests if name not in real]
        for index, group in enumerate(split(tests, max(1, round(options.jobs * len(tests) / len(names))))):
            jobs.append((bundle, group, logs / f"{target}-{index}.txt"))

    results, failed = {}, False
    for batch, workers in ((jobs, options.jobs), (alone, 1)):
        with ThreadPoolExecutor(workers) as pool:
            for code, finished, missing, errors, log in pool.map(run, batch):
                results.update(finished)
                if code or missing or errors:
                    failed = True
                    print(f"\n{log}: exit {code}")
                    print("\n".join(errors[:20] + [f"No result: {name}" for name in missing[:20]]))

    states = [state for state, _ in results.values()]
    print(f"\n{states.count('passed')} passed, {states.count('failed')} failed, {states.count('skipped')} skipped, "
          f"{len(names) - len(results)} without a result. "
          f"Build {built - started:.0f} s, tests {time.monotonic() - built:.0f} s.")
    print("Slowest: " + ", ".join(f"{name.split('/')[1]} {seconds:.1f} s" for name, (_, seconds) in
                                  sorted(results.items(), key=lambda item: -item[1][1])[:5]))
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
