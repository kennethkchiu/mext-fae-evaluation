#!/usr/bin/env bash
#
# 07_run_compute.sh — Guarded runner for the COMPUTE-bound hot/cold workload.
#
# This is the pattern MEXT accelerates: heavy compute on a hot set that fits in
# reduced DRAM, with a large cold region touched only rarely (COLD_PCT). Flash
# latency for the occasional cold page hides behind arithmetic.
#
# Tune FLOPS: higher => more compute-bound => MEXT should track baseline closer.
# Lower => more memory-bound => shows where MEXT stops helping. Sweep it to draw
# the "performance vs DRAM%" curve from the whitepaper.
#
# ALWAYS run under tmux. Same guard/proof/discard-#1 discipline.
#
# Usage:  ./07_run_compute.sh <baseline|mext5050> [runs]
# Env:
#   C_GB       total region GB (default 520 — overflows 383GB 50/50 DRAM)
#   HOT_GB     hot set GB (default 96 — fits in 383GB DRAM)
#   COLD_PCT   percent of accesses hitting cold region (default 1.0)
#   ACC_M      accesses in millions (default 2000)
#   FLOPS      FLOPs per access (default 4000 — compute-bound)
#   THREADS    (default 64)

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [runs]}"
RUNS="${2:-3}"
C_GB="${C_GB:-520}"; HOT_GB="${HOT_GB:-96}"; COLD_PCT="${COLD_PCT:-1.0}"
ACC_M="${ACC_M:-2000}"; FLOPS="${FLOPS:-4000}"; THREADS="${THREADS:-64}"
BIN="${HERE}/compute_mem"
mkdir -p "$OUTDIR"

# Rebuild when the source is newer -- previously the binary was only built if
# entirely absent, so editing the .c silently benchmarked the stale binary.
build_if_stale "$BIN" "${HERE}/compute_mem.c" -lm

require_tmux "$@"

# Shared guard: 05/06/07 previously only checked that mextd was RUNNING.
# That accepts a Memory-Doubling box as the "mext5050" arm -- DRAM never
# halved, the region fits entirely in DRAM, and the arm measures nothing
# while looking fast. guard_arm also requires a memmap= DRAM cap.
detect_mode
print_mode
guard_arm "$ARM"


STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUTDIR}/compute_${ARM}_${STAMP}.csv"
# capture_proof replaces an inline `{...} | tee` block: with pipefail, a
# missing mext_status.sh made that group exit 1 and killed the script before
# any run -- silently, with an empty CSV.
PROOF="$(capture_proof "compute" "$ARM" "$STAMP")"
write_manifest "${OUTDIR}/compute_${ARM}_manifest_${STAMP}.json" \
    "workload=compute" "arm=${ARM}" "runs=${RUNS}" "region_gb=${C_GB}" "hot_gb=${HOT_GB}" "cold_pct=${COLD_PCT}" "accesses_m=${ACC_M}" "flops=${FLOPS}" "threads=${THREADS}"

echo "run,kept,time_s,accesses_per_s,est_GFLOPS,cold_hits" > "$RESULT"
for i in $(seq 1 "$RUNS"); do
    KEEP="yes"; [ "$i" -eq 1 ] && KEEP="no"
    echo "--- run ${i}/${RUNS} (kept=${KEEP}) ---"
    # A run that OOMs or a grep that matches nothing used to kill the script
    # mid-loop under pipefail, leaving a truncated CSV that 03_compare.sh then
    # averaged as if it were complete. Record the failure and keep going.
    if ! OUT=$("$BIN" "$C_GB" "$HOT_GB" "$COLD_PCT" "$ACC_M" "$FLOPS" "$THREADS" 2>&1); then
        c_red "[FAIL] run ${i} exited non-zero:"; echo "$OUT" | tail -5
        echo "${i},FAILED,,,," >> "$RESULT"
        continue
    fi
    echo "$OUT"
    T=$(printf '%s' "$OUT" | grep -o 'time_s=[0-9.]*'          | cut -d= -f2 || true)
    A=$(printf '%s' "$OUT" | grep -o 'accesses_per_s=[0-9.]*'  | cut -d= -f2 || true)
    G=$(printf '%s' "$OUT" | grep -o 'est_GFLOPS=[0-9.]*'      | cut -d= -f2 || true)
    H=$(printf '%s' "$OUT" | grep -o 'cold_hits=[0-9]*'        | cut -d= -f2 || true)
    if [ -z "$T" ]; then
        warn "run ${i}: could not parse time_s from output"
        echo "${i},FAILED,,,," >> "$RESULT"
        continue
    fi
    echo "${i},${KEEP},${T},${A},${G},${H}" >> "$RESULT"
done
echo "Saved: ${RESULT}"; echo "Proof: ${PROOF}"
