#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="${1:?root path required}"
SNAPSHOT="${2:?snapshot path required}"
DURATION="${3:-30}"
shift 2
if (($#)); then
    shift
fi
cd "$PROJECT_ROOT"
swift build -c release

LOG_DIR="$PROJECT_ROOT/benchmarks/results"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/watch-$(date +%Y%m%d-%H%M%S).csv"
COMMAND=(.build/release/space-helper watch "$ROOT" --snapshot "$SNAPSHOT" --duration "$DURATION" --exclude "$LOG")
for path in "$@"; do
    COMMAND+=(--exclude "$path")
done

"${COMMAND[@]}" > /dev/null 2>&1 &
PID=$!
START=$(date +%s)
printf 'seconds,rss_kib,cpu_time,vsz_kib\n' > "$LOG"
cleanup() {
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
}
trap cleanup EXIT

while kill -0 "$PID" 2>/dev/null; do
    STATE=$(ps -o stat= -p "$PID" 2>/dev/null || true)
    if [[ "$STATE" == Z* ]]; then
        break
    fi
    NOW=$(date +%s)
    read -r RSS VSZ CPU_TIME < <(ps -o rss= -o vsz= -o time= -p "$PID")
    printf '%s,%s,%s,%s\n' "$((NOW - START))" "$RSS" "$CPU_TIME" "$VSZ" >> "$LOG"
    sleep 1
done
wait "$PID" || true
printf 'result: %s\n' "$LOG"
