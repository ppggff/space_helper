#!/bin/bash
# 量化 hard-link / clone 去重口径相对真实物理占用的偏差。
#
# 做法：每个用例在独立目录里构造数据，用卷可用空间的差作为物理占用的真值，
# 再用 space-helper scan 得到 raw / 去重后 / 可释放三个口径，最后输出对比表。
#
# 用法：Scripts/measure_clone_bias.sh [SIZE_MB] [WORK_DIR]
# 结果写入 benchmarks/results/clone-bias-<timestamp>.csv（不提交）。
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIZE_MB="${1:-128}"
WORK_PARENT="${2:-${TMPDIR:-/tmp}}"
CLI="$PROJECT_ROOT/.build/release/space-helper"
RESULTS_DIR="$PROJECT_ROOT/benchmarks/results"
STAMP="$(date +%Y%m%d-%H%M%S)"
CSV="$RESULTS_DIR/clone-bias-$STAMP.csv"

if [ ! -x "$CLI" ]; then
    echo "missing $CLI; run: swift build -c release" >&2
    exit 1
fi
mkdir -p -- "$RESULTS_DIR" "$WORK_PARENT"
WORK_PARENT="$(cd -- "$WORK_PARENT" && pwd -P)"
WORK="$(mktemp -d "$WORK_PARENT/space-helper-clone-bias.XXXXXXXX")"
trap 'rm -rf -- "$WORK"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# 采样取中位数，避开瞬时抖动
median_free_mb() {
    python3 - "$WORK" <<'PY'
import os, statistics, sys, time
samples = []
for _ in range(5):
    s = os.statvfs(sys.argv[1])
    samples.append(s.f_bavail * s.f_frsize / 1048576)
    time.sleep(0.1)
print(f"{statistics.median(samples):.3f}")
PY
}

# 输出：logical raw unique freeable fileCount
scan_totals() {
    "$CLI" scan "$1" --output "$2" 2>/dev/null | python3 -c '
import json, sys
t = json.load(sys.stdin)["totals"]
print(t["logicalSize"], t["allocatedSize"], t["uniqueAllocatedSize"], t["freeableSize"], t["fileCount"])
'
}

fill_random() {
    head -c $(( SIZE_MB * 1024 * 1024 )) /dev/urandom > "$1"
}

build_independent() {
    local dir=$1
    for i in 0 1 2 3; do fill_random "$dir/independent-$i.bin"; done
}

build_hardlink() {
    local dir=$1
    fill_random "$dir/original.bin"
    for i in 0 1 2; do ln "$dir/original.bin" "$dir/link-$i.bin"; done
}

build_full_clone() {
    local dir=$1
    fill_random "$dir/original.bin"
    for i in 0 1 2; do cp -c "$dir/original.bin" "$dir/clone-$i.bin"; done
}

# 一个 clone 中间改写一半：共享块被 COW 拆开，产生 partial clone
build_partial_clone() {
    local dir=$1
    fill_random "$dir/original.bin"
    cp -c "$dir/original.bin" "$dir/clone.bin"
    local half=$(( SIZE_MB / 2 ))
    dd if=/dev/urandom of="$dir/clone.bin" bs=1m seek="$half" count="$half" conv=notrunc status=none
}

# 3 个 clone 里有一个改写 1/4：家族内共享程度不一致
build_partial_family() {
    local dir=$1
    fill_random "$dir/original.bin"
    for i in 0 1 2; do cp -c "$dir/original.bin" "$dir/clone-$i.bin"; done
    local quarter=$(( SIZE_MB / 4 ))
    dd if=/dev/urandom of="$dir/clone-0.bin" bs=1m seek=0 count="$quarter" conv=notrunc status=none
}

printf 'case,files,logical_bytes,raw_bytes,unique_bytes,freeable_bytes,physical_bytes,raw_err_pct,unique_err_pct,freeable_err_pct\n' > "$CSV"

run_case() {
    local name=$1 builder=$2
    local dir="$WORK/$name"
    mkdir "$dir"
    sync
    local before
    before=$(median_free_mb)
    "$builder" "$dir"
    sync
    local after
    after=$(median_free_mb)

    local snapshot="$WORK/$name.shidx"
    local logical raw unique freeable files
    read -r logical raw unique freeable files <<< "$(scan_totals "$dir" "$snapshot")"

    python3 - "$name" "$files" "$logical" "$raw" "$unique" "$freeable" "$before" "$after" "$CSV" <<'PY'
import sys
name, files, logical, raw, unique, freeable, before, after, csv_path = sys.argv[1:10]
physical = (float(before) - float(after)) * 1024 * 1024
raw, unique, freeable = int(raw), int(unique), int(freeable)
def err(value):
    return "n/a" if physical <= 0 else f"{(value - physical) / physical * 100:+.1f}"
row = f"{name},{files},{logical},{raw},{unique},{freeable},{physical:.0f},{err(raw)},{err(unique)},{err(freeable)}"
print(row)
with open(csv_path, "a") as handle:
    handle.write(row + "\n")
PY

    rm -rf "$dir" "$snapshot"
    sync
}

echo "size=${SIZE_MB}MB work=$WORK"
run_case independent    build_independent
run_case hardlink       build_hardlink
run_case full_clone     build_full_clone
run_case partial_clone  build_partial_clone
run_case partial_family build_partial_family

echo "csv: $CSV"
