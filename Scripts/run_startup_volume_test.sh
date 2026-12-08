#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DURATION="${1:-60}"
CATCHUP_TIMEOUT="${2:-600}"
cd "$PROJECT_ROOT"
swift build -c release

RESULT_DIR="$PROJECT_ROOT/benchmarks/results"
mkdir -p "$RESULT_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
SNAPSHOT="$RESULT_DIR/startup-volume-$STAMP.shidx"
DIAGNOSTICS="$RESULT_DIR/startup-volume-$STAMP.jsonl"
RESTART_DIAGNOSTICS="$RESULT_DIR/startup-volume-$STAMP-restart.jsonl"
CONSOLE="$RESULT_DIR/startup-volume-$STAMP-console.txt"
SAMPLES="$RESULT_DIR/startup-volume-$STAMP.csv"
FOOTPRINTS="$RESULT_DIR/startup-volume-$STAMP-footprint.txt"
COMMAND=(.build/release/space-helper watch / --snapshot "$SNAPSHOT" --duration "$DURATION" --catchup-timeout "$CATCHUP_TIMEOUT" --catchup-stable 2 --diagnostics "$DIAGNOSTICS" --exclude "$RESULT_DIR")

printf 'date: %s\nroot: /\nduration_seconds: %s\ncatchup_timeout_seconds: %s\n' "$(date -Iseconds)" "$DURATION" "$CATCHUP_TIMEOUT" > "$CONSOLE"
"${COMMAND[@]}" >> "$CONSOLE" 2>&1 &
PID=$!
START=$(date +%s)
LAST_FOOTPRINT=0
printf 'seconds,rss_kib,cpu_percent,cpu_time,vsz_kib\n' > "$SAMPLES"
cleanup() {
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
}
trap cleanup EXIT

while kill -0 "$PID" 2>/dev/null; do
    STATE=$(ps -o stat= -p "$PID" 2>/dev/null || true)
    if [[ "$STATE" == Z* ]]; then break; fi
    NOW=$(date +%s)
    read -r RSS CPU VSZ CPU_TIME < <(ps -o rss= -o %cpu= -o vsz= -o time= -p "$PID")
    printf '%s,%s,%s,%s,%s\n' "$((NOW - START))" "$RSS" "$CPU" "$CPU_TIME" "$VSZ" >> "$SAMPLES"
    if ((NOW - START - LAST_FOOTPRINT >= 15)); then
        printf '\nseconds=%s\n' "$((NOW - START))" >> "$FOOTPRINTS"
        footprint -p "$PID" >> "$FOOTPRINTS" 2>&1 || true
        LAST_FOOTPRINT=$((NOW - START))
    fi
    sleep 1
done
wait "$PID"
trap - EXIT

.build/release/space-helper watch / --snapshot "$SNAPSHOT" --duration 2 \
    --diagnostics "$RESTART_DIAGNOSTICS" --exclude "$RESULT_DIR" >> "$CONSOLE" 2>&1
printf 'snapshot: %s\ndiagnostics: %s\nrestart_diagnostics: %s\nsamples: %s\nfootprints: %s\nconsole: %s\n' \
    "$SNAPSHOT" "$DIAGNOSTICS" "$RESTART_DIAGNOSTICS" "$SAMPLES" "$FOOTPRINTS" "$CONSOLE"
