#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURE="${1:-$PROJECT_ROOT/benchmarks/fixtures/synthetic-100k}"
RUNS="${2:-3}"
DIRECTORIES="${3:-256}"
FILES_PER_DIRECTORY="${4:-390}"
RESULT_DIR="$PROJECT_ROOT/benchmarks/results"
RESULT="$RESULT_DIR/benchmark-$(date +%Y%m%d-%H%M%S).txt"

cd "$PROJECT_ROOT"
python3 Scripts/generate_benchmark_fixture.py "$FIXTURE" --directories "$DIRECTORIES" --files-per-directory "$FILES_PER_DIRECTORY"
swift build -c release
mkdir -p "$RESULT_DIR"

{
    printf 'date: %s\n' "$(date -Iseconds)"
    printf 'fixture: %s\n' "$FIXTURE"
    printf 'runs: %s\n' "$RUNS"
    sw_vers
    uname -m
    sysctl -n machdep.cpu.brand_string
    sysctl -n hw.memsize
    printf '\n== space-helper scan and search ==\n'
    /usr/bin/time -l .build/release/space-helper benchmark "$FIXTURE" --runs "$RUNS" --query file-0001
    printf '\n== du ==\n'
    for _ in $(seq 1 "$RUNS"); do
        /usr/bin/time -l du -sh "$FIXTURE"
    done
} 2>&1 | tee "$RESULT"

printf 'result: %s\n' "$RESULT"
