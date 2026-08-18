#!/usr/bin/env bash
#
# 05_run_zipf.sh — Guarded runner for the skewed-access (hot/cold) memory workload.
#
# This is the RIGHT proxy for MEXT: a small hot set over a large cold dataset,
# matching the ~15-30%-hot pattern MEXT targets (per MEXT EDA whitepaper). Unlike
# GAPBS full-sweep kernels, this lets MEXT's predictive prefetch actually work.
#
# Same discipline as 04_run_arm.sh: detects memory mode, verifies it matches the
# arm, captures proof, runs N times discarding run #1.
#
# Usage:
#   ./05_run_zipf.sh <baseline|mext5050> [runs]
#
# Env:
#   ZIPF_GB       region size GB (default 520 — overflows 383GB 50/50 DRAM)
#   HOT_FRAC      fraction of pages hot (default 0.20)
#   HOT_WEIGHT    fraction of accesses to hot pages (default 0.80)
#   ACC_M         accesses in millions (default 4000 = 4B)
#   THREADS       (default 64)

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [runs]}"
RUNS="${2:-3}"
ZIPF_GB="${ZIPF_GB:-520}"
HOT_FRAC="${HOT_FRAC:-0.20}"
HOT_WEIGHT="${HOT_WEIGHT:-0.80}"
ACC_M="${ACC_M:-4000}"
THREADS="${THREADS:-64}"
BIN="${HERE}/zipf_mem"
mkdir -p "$OUTDIR"

# Build if needed
# Rebuild when the source is newer -- previously the binary was only built if
# entirely absent, so editing the .c silently benchmarked the stale binary.
build_if_stale "$BIN" "${HERE}/zipf_mem.c"

# --- Detect state (same logic as 04) ---
require_tmux "$@"

# Shared guard: 05/06/07 previously only checked that mextd was RUNNING.
# That accepts a Memory-Doubling box as the "mext5050" arm -- DRAM never
# halved, the region fits entirely in DRAM, and the arm measures nothing
# while looking fast. guard_arm also requires a memmap= DRAM cap.
detect_mode
print_mode
guard_arm "$ARM"


STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUTDIR}/zipf_${ARM}_${STAMP}.csv"
# capture_proof replaces an inline `{...} | tee` block: with pipefail, a
# missing mext_status.sh made that group exit 1 and killed the script before
# any run -- silently, with an empty CSV.
PROOF="$(capture_proof "zipf" "$ARM" "$STAMP")"
write_manifest "${OUTDIR}/zipf_${ARM}_manifest_${STAMP}.json" \
    "workload=zipf" "arm=${ARM}" "runs=${RUNS}" "region_gb=${ZIPF_GB}" "hot_frac=${HOT_FRAC}" "hot_weight=${HOT_WEIGHT}" "accesses_m=${ACC_M}" "threads=${THREADS}"

echo "run,kept,time_s,accesses_per_s" > "$RESULT"
for i in $(seq 1 "$RUNS"); do
    KEEP="yes"; [ "$i" -eq 1 ] && KEEP="no"
    echo "--- run ${i}/${RUNS} (kept=${KEEP}) ---"
    # A run that OOMs or a grep that matches nothing used to kill the script
    # mid-loop under pipefail, leaving a truncated CSV that 03_compare.sh then
    # averaged as if it were complete. Record the failure and keep going.
    if ! OUT=$("$BIN" "$ZIPF_GB" "$HOT_FRAC" "$HOT_WEIGHT" "$ACC_M" "$THREADS" 2>&1); then
        c_red "[FAIL] run ${i} exited non-zero:"; echo "$OUT" | tail -5
        echo "${i},FAILED,," >> "$RESULT"; continue
    fi
    echo "$OUT"
    T=$(printf '%s' "$OUT" | grep -o 'time_s=[0-9.]*'         | cut -d= -f2 || true)
    A=$(printf '%s' "$OUT" | grep -o 'accesses_per_s=[0-9.]*' | cut -d= -f2 || true)
    if [ -z "$T" ]; then
        warn "run ${i}: could not parse time_s from output"
        echo "${i},FAILED,," >> "$RESULT"; continue
    fi
    echo "${i},${KEEP},${T},${A}" >> "$RESULT"
done

echo "Saved: ${RESULT}"
echo "Proof: ${PROOF}"
