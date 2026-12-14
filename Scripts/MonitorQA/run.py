#!/usr/bin/env python3
"""Run a signed user-session trial. No application installation or administrator service."""
import argparse
import json
import os
from pathlib import Path
import shutil
import tempfile

from build import PROJECT, baseline, git, variants
from lifecycle import lifecycle
from performance import compare
from session import Trial, require


def evaluate(work, base, seconds, runs):
    trial = Trial(work)
    measurements = []
    with trial.registered() as pid:
        results = lifecycle(trial, pid)
        for i in range(runs):
            # Separate generated inputs and cold caches for each paired run.
            measurements.append(compare(trial, base, seconds, i))
    return dict(lifecycle=results, performance=measurements)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=10)
    parser.add_argument("--runs", type=int, default=2)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    require(os.getuid() != 0 and not args.output.exists(), "Use a new report path as a regular user")
    require(args.runs > 0 and args.seconds >= 3, "Invalid sample parameters")
    revision = git("rev-parse", "main")
    require(git("rev-parse", "HEAD") == revision, "Run from the main baseline with the pilot changes applied")
    (PROJECT / "build").mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="monitor-trial.", dir=PROJECT / "build"))
    try:
        baseline(work, revision)
        variants(work)
        require(git("rev-parse", "main") == revision, "main changed during build")
        result = evaluate(work, work / "base", args.seconds, args.runs)
        with args.output.open("x") as out:
            json.dump(dict(baseline=revision, **result), out, indent=2)
            out.write("\n")
    finally:
        # Never remove the executable needed to unregister a surviving job.
        path = work / "id"
        if path.exists() and (Path.home() / "Library/Application Support" / path.read_text()).exists():
            print("QA state still exists. Preserved", work)
        else:
            shutil.rmtree(work)


if __name__ == "__main__":
    main()
