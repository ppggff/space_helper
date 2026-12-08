#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="${1:?root path required}"
DURATION="${2:-3600}"
EVENT_DIR="$PROJECT_ROOT/benchmarks/fixtures/soak-live"
case "$EVENT_DIR" in
    "$ROOT"/*) ;;
    *) printf 'event fixture must be under the watched root\n' >&2; exit 1 ;;
esac
if [[ -e "$EVENT_DIR" ]]; then
    printf 'refusing to overwrite existing %s\n' "$EVENT_DIR" >&2
    exit 1
fi

RESULT_DIR="$PROJECT_ROOT/benchmarks/results"
mkdir -p "$RESULT_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
SNAPSHOT="$RESULT_DIR/soak-$STAMP.shidx"
SAMPLES="$RESULT_DIR/soak-$STAMP.csv"
WATCH_LOG="$RESULT_DIR/soak-$STAMP-watch.txt"
WRITER_LOG="$RESULT_DIR/soak-$STAMP-events.txt"
RESTART_LOG="$RESULT_DIR/soak-$STAMP-restart.txt"
VERIFY_LOG="$RESULT_DIR/soak-$STAMP-verify.txt"
EXCLUDES=(
    --exclude "$RESULT_DIR"
    --exclude "$SAMPLES"
    --exclude "$WATCH_LOG"
    --exclude "$WRITER_LOG"
    --exclude "$RESTART_LOG"
    --exclude "$VERIFY_LOG"
)
WATCH_PID=""
WRITER_PID=""
cleanup() {
    if [[ -n "$WATCH_PID" ]]; then kill "$WATCH_PID" 2>/dev/null || true; fi
    if [[ -n "$WRITER_PID" ]]; then kill "$WRITER_PID" 2>/dev/null || true; fi
    rm -rf "$EVENT_DIR"
}
trap cleanup EXIT

cd "$PROJECT_ROOT"
swift build -c release
mkdir -p "$EVENT_DIR/live"
python3 - "$EVENT_DIR" "$DURATION" > "$WRITER_LOG" 2>&1 <<'PY' &
import os
import pathlib
import sys
import time

root = pathlib.Path(sys.argv[1])
duration = float(sys.argv[2])
folder = root / "live"
deadline = time.monotonic() + max(1, duration - 5)
index = 0
while time.monotonic() < deadline:
    temporary = folder / f"soak-{index}.tmp"
    final = folder / f"soak-{index}.dat"
    temporary.write_bytes(b"space-helper" * 16)
    os.replace(temporary, final)
    with final.open("ab") as output:
        output.write(b"updated" * 16)
    if index >= 100:
        (folder / f"soak-{index - 100}.dat").unlink(missing_ok=True)
    if index % 25 == 24:
        destination = root / ("moved" if folder.name == "live" else "live")
        os.rename(folder, destination)
        folder = destination
    index += 1
    time.sleep(0.05)
(root / "soak-final.txt").write_text(f"operations={index}\n")
print(f"operations={index}")
PY
WRITER_PID=$!

.build/release/space-helper watch "$ROOT" \
    --snapshot "$SNAPSHOT" --duration "$DURATION" "${EXCLUDES[@]}" > "$WATCH_LOG" 2>&1 &
WATCH_PID=$!
printf 'seconds,rss_kib,vsz_kib\n' > "$SAMPLES"
START="$(date +%s)"
while kill -0 "$WATCH_PID" 2>/dev/null; do
    STATE="$(ps -o stat= -p "$WATCH_PID" 2>/dev/null || true)"
    if [[ "$STATE" == Z* ]]; then break; fi
    NOW="$(date +%s)"
    read -r RSS VSZ < <(ps -o rss= -o vsz= -p "$WATCH_PID")
    printf '%s,%s,%s\n' "$((NOW - START))" "$RSS" "$VSZ" >> "$SAMPLES"
    sleep 1
done
wait "$WATCH_PID"
WATCH_PID=""
wait "$WRITER_PID"
WRITER_PID=""

/usr/bin/time -l .build/release/space-helper watch "$ROOT" \
    --snapshot "$SNAPSHOT" --duration 2 "${EXCLUDES[@]}" > "$RESTART_LOG" 2>&1
/usr/bin/time -l .build/release/space-helper verify "$SNAPSHOT" "$ROOT" \
    "${EXCLUDES[@]}" > "$VERIFY_LOG" 2>&1
printf 'snapshot: %s\nsamples: %s\nwatch: %s\nevents: %s\nrestart: %s\nverify: %s\n' \
    "$SNAPSHOT" "$SAMPLES" "$WATCH_LOG" "$WRITER_LOG" "$RESTART_LOG" "$VERIFY_LOG"
