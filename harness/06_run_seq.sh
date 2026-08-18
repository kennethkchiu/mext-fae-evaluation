#!/usr/bin/env bash
#
# 06_run_seq.sh — Guarded runner for the PREDICTABLE-access workload (seq_mem).
#
# This replaces the random zipf workload, which defeated MEXT's predictor (331x).
# seq_mem sweeps the cold region SEQUENTIALLY (learnable/prefetchable) while
# revisiting a hot working set — the pattern MEXT is designed to accelerate.
#
# Same discipline: detect mode, verify arm, capture proof, N runs discarding #1.
# ALWAYS run under tmux (SSH drops kill foreground jobs).
#
# Usage:  ./06_run_seq.sh <baseline|mext5050> [runs]
# Env:
#   SEQ_GB       total region GB (default 520 — overflows 383GB 50/50 DRAM)
#   HOT_GB       hot working-set GB (default 96 — fits in 383GB DRAM comfortably)
#   ITERS        sweep iterations (default 4 — lets MEXT's engine learn/adapt)
#   THREADS      (default 64)
#   REVISITS     hot touches per cold page (default 8)

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [runs]}"
RUNS="${2:-3}"
SEQ_GB="${SEQ_GB:-520}"
HOT_GB="${HOT_GB:-96}"
ITERS="${ITERS:-4}"
THREADS="${THREADS:-64}"
REVISITS="${REVISITS:-8}"
BIN="${HERE}/seq_mem"
mkdir -p "$OUTDIR"

# Rebuild when the source is newer -- previously the binary was only built if
# entirely absent, so editing the .c silently benchmarked the stale binary.
build_if_stale "$BIN" "${HERE}/seq_mem.c"

require_tmux "$@"

# Shared guard: 05/06/07 previously only checked that mextd was RUNNING.
# That accepts a Memory-Doubling box as the "mext5050" arm -- DRAM never
# halved, the region fits entirely in DRAM, and the arm measures nothing
# while looking fast. guard_arm also requires a memmap= DRAM cap.
detect_mode
print_mode
guard_arm "$ARM"


STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUTDIR}/seq_${ARM}_${STAMP}.csv"
# capture_proof replaces an inline `{...} | tee` block: with pipefail, a
# missing mext_status.sh made that group exit 1 and killed the script before
# any run -- silently, with an empty CSV.
PROOF="$(capture_proof "seq" "$ARM" "$STAMP")"
write_manifest "${OUTDIR}/seq_${ARM}_manifest_${STAMP}.json" \
    "workload=seq" "arm=${ARM}" "runs=${RUNS}" "region_gb=${SEQ_GB}" "hot_gb=${HOT_GB}" "iters=${ITERS}" "threads=${THREADS}" "revisits=${REVISITS}"

echo "run,kept,time_s,cold_sweep_GBps" > "$RESULT"
for i in $(seq 1 "$RUNS"); do
    KEEP="yes"; [ "$i" -eq 1 ] && KEEP="no"
    echo "--- run ${i}/${RUNS} (kept=${KEEP}) ---"
    # A run that OOMs or a grep that matches nothing used to kill the script
    # mid-loop under pipefail, leaving a truncated CSV that 03_compare.sh then
    # averaged as if it were complete. Record the failure and keep going.
    if ! OUT=$("$BIN" "$SEQ_GB" "$HOT_GB" "$ITERS" "$THREADS" "$REVISITS" 2>&1); then
        c_red "[FAIL] run ${i} exited non-zero:"; echo "$OUT" | tail -5
        echo "${i},FAILED,," >> "$RESULT"; continue
    fi
    echo "$OUT"
    T=$(printf '%s' "$OUT" | grep -o 'time_s=[0-9.]*'          | cut -d= -f2 || true)
    G=$(printf '%s' "$OUT" | grep -o 'cold_sweep_GBps=[0-9.]*' | cut -d= -f2 || true)
    if [ -z "$T" ]; then
        warn "run ${i}: could not parse time_s from output"
        echo "${i},FAILED,," >> "$RESULT"; continue
    fi
    echo "${i},${KEEP},${T},${G}" >> "$RESULT"
done

echo "Saved: ${RESULT}"
echo "Proof: ${PROOF}"
