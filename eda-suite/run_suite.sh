#!/usr/bin/env bash
#
# run_suite.sh — run the whole EDA workload suite on ONE arm and record a CSV.
#
# WHAT THIS IS FOR
#   AMD's EDA table lists eleven tools with wildly different memory shapes. Only
#   some of them are sensible places to deploy MEXT. This suite runs a
#   representative workload for each shape on both arms so the recommendation is
#   MEASURED per tool rather than extrapolated from one result.
#
#   Run it twice — once with the box in `baseline` (755 GB DRAM, MEXT off) and
#   once in `mext5050` (383 GB DRAM + 389 GB MEXT) — then compare_suite.py pairs
#   the two CSVs into per-tool verdicts.
#
# WHY EACH WORKLOAD IS HERE (aggregate footprint from AMD's own table,
# jobs-per-host x memory-per-job on a 96-core class node):
#
#   redhawk_mem    960 GB  IR/EM analysis. AMD lists "disk" as a performance
#                          LEVER, i.e. it already spills. Best MEXT candidate.
#   formality_mem  720 GB  Equivalence checking. Proven cones retire and never
#                          come back - a growing, genuinely cold region.
#   primesim_mem   684 GB  SPICE transient. Waveform history is append-only.
#                          Already MEASURED at 96.5% of pure DRAM.
#   synth_mem      672 GB  Synthesis. Whole netlist under transformation; only
#                          the technology library is cold.
#   atpg_mem       576 GB  Test pattern generation. Fault list collapses, but
#                          the circuit stays hot. Genuinely ambiguous.
#   vcs_mem        432 GB  RTL simulation. AMD lists memory LATENCY as a lever -
#                          expected to LOSE. Included to prove where not to deploy.
#   calibre_mem    384 GB  Physical DRC. Streams the whole layout every rule pass
#                          - no cold tier at all. Expected to LOSE.
#   sta_mem        323 GB  Static timing analysis. Re-walks the same graph per
#                          corner. Already MEASURED at 72.7%.
#
# A workload that shows MEXT LOSING is as valuable as one that shows it winning:
# it is what lets an FAE say "do not deploy MEXT on your DRC or simulation farm."
#
# ALWAYS run under tmux — these are long, and a dropped SSH session kills the run.
#
# Usage:   ./run_suite.sh <baseline|mext5050> [runs_per_workload]
# Env:
#   FOOTPRINT_GB   per-workload footprint (default 410)
#   THREADS        (default 64)
#   ONLY           space-separated subset, e.g. ONLY="redhawk_mem vcs_mem"
#   QUICK          =1 shrink every workload for a smoke test (~1 min total)

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
HARNESS="$(cd "${HERE}/../mext-fae-harness" && pwd)"
# shellcheck source=../mext-fae-harness/_lib.sh
source "${HARNESS}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [runs]}"
RUNS="${2:-2}"
FOOTPRINT_GB="${FOOTPRINT_GB:-410}"
THREADS="${THREADS:-64}"
QUICK="${QUICK:-0}"
SRC="${HERE}/src"
OUT="${HERE}/results"
mkdir -p "$OUT"

# ---------------------------------------------------------------------------
# Workload table: name | args at full scale | args for QUICK smoke test
# The first arg of every workload is total_GB and is substituted at run time.
# ---------------------------------------------------------------------------
# CALIBRATED 2026-08-09 on labhost at 410 GB, targeting ~90 s of analysis
# each so the one-time fault-in is amortised (the >=10x rule from RESULTS_LOG
# 7.10 — a short run measures the LOAD, not the tool).
#
# The first number in each FULL entry is the HOT-region size, and it matters as
# much as the iteration count. Sizing calibre at geoms_M=200 put only 4.5 GB of
# 410 in the swept database, which turned a full-sweep workload into a
# mostly-cold one and would have made DRC look like a GOOD MEXT case — the exact
# opposite of the truth. Hot-region proportions are now realistic per tool.
declare -A FULL QUICKA
FULL[redhawk_mem]="1000 2900 ${THREADS} 12";       QUICKA[redhawk_mem]="4 20 16 8"
FULL[formality_mem]="100 3 ${THREADS} 40000";      QUICKA[formality_mem]="2 3 16 200"
FULL[primesim_mem]="40 20000 ${THREADS} 0.15 8";   QUICKA[primesim_mem]="2 400 16 0.15 4"
FULL[synth_mem]="2000 175 ${THREADS} 400";         QUICKA[synth_mem]="3 4 16 100"
FULL[atpg_mem]="2000 1100 ${THREADS} 40";          QUICKA[atpg_mem]="3 60 16 20"
FULL[vcs_mem]="10000 16000 ${THREADS} 96";         QUICKA[vcs_mem]="3 40 16 16"
FULL[calibre_mem]="15000 100 ${THREADS} 6";        QUICKA[calibre_mem]="20 4 16 3"
FULL[sta_mem]="20 3000 ${THREADS} 0.20";           QUICKA[sta_mem]="2 200 16 0.20"

ORDER="redhawk_mem formality_mem primesim_mem synth_mem atpg_mem vcs_mem calibre_mem sta_mem"
[ -n "${ONLY:-}" ] && ORDER="$ONLY"

require_tmux "$@"
detect_mode
print_mode
guard_arm "$ARM"

STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUT}/suite_${ARM}_${STAMP}.csv"
PROOF="$(capture_proof "suite" "$ARM" "$STAMP")"
write_manifest "${OUT}/suite_${ARM}_manifest_${STAMP}.json" \
    "suite=eda" "arm=${ARM}" "runs=${RUNS}" "footprint_gb=${FOOTPRINT_GB}" \
    "threads=${THREADS}" "quick=${QUICK}" "workloads=${ORDER}"

echo "workload,run,kept,time_s,cold_demand_GBps" > "$RESULT"

for W in $ORDER; do
    BIN="${SRC}/${W}"
    SRCF="${SRC}/${W}.c"
    if [ ! -f "$SRCF" ]; then warn "no source for ${W} — skipping"; continue; fi
    build_if_stale "$BIN" "$SRCF" -lm

    if [ "$QUICK" = "1" ]; then
        GB=8; ARGS="${QUICKA[$W]}"
    else
        GB="$FOOTPRINT_GB"; ARGS="${FULL[$W]}"
    fi

    echo ""
    c_grn "=== ${W}  (${GB} GB, args: ${ARGS}) ==="
    for i in $(seq 1 "$RUNS"); do
        # Run #1 is warm-up per MEXT's Testing Guide. With RUNS=1 we keep it and
        # say so, rather than silently reporting a warm-up number as the result.
        KEEP="yes"
        if [ "$i" -eq 1 ] && [ "$RUNS" -gt 1 ]; then KEEP="no"; fi
        printf '  run %d/%d (kept=%s) ... ' "$i" "$RUNS" "$KEEP"
        # shellcheck disable=SC2086
        if ! O=$("$BIN" "$GB" $ARGS 2>/dev/null); then
            c_red "FAILED"
            c_red "    if the box is now unresponsive this is the v1.1.0 driver"
            c_red "    defect — recover with: python remote/bmc.py cycle"
            echo "${W},${i},FAILED,," >> "$RESULT"
            continue
        fi
        T=$(printf '%s' "$O" | grep -o 'time_s=[0-9.]*'           | cut -d= -f2 || true)
        C=$(printf '%s' "$O" | grep -o 'cold_demand_GBps=[0-9.]*' | cut -d= -f2 || true)
        if [ -z "$T" ]; then
            c_red "UNPARSABLE"; echo "${W},${i},FAILED,," >> "$RESULT"; continue
        fi
        echo "${T} s"
        echo "${W},${i},${KEEP},${T},${C:-}" >> "$RESULT"
    done
done

echo ""
c_grn "=== per-workload means (kept runs only) ==="
awk -F, 'NR>1 && $3=="yes" && $4!="" {n[$1]++; s[$1]+=$4}
         END{ for (w in n) printf "  %-16s %8.2f s  (n=%d)\n", w, s[w]/n[w], n[w] }' \
    "$RESULT" | sort

echo ""
echo "Saved: ${RESULT}"
echo "Proof: ${PROOF}"
echo ""
echo "Now run the OTHER arm, then:  python3 compare_suite.py <baseline.csv> <mext.csv>"
