#!/usr/bin/env bash
#
# 12_run_sta_ab.sh — Guarded runner for the STA (static timing analysis) workload.
#
# THIS IS THE HEADLINE WORKLOAD. Read this comment before you run it.
#
# WHAT IT MODELS
#   PrimeTime/Tempus-style signoff STA. A timing database is loaded once, then
#   traversed repeatedly — once per analysis corner/mode. sta_mem reproduces the
#   four structural properties that actually decide whether MEXT helps:
#     1. Node state (hot) is a SEPARATE allocation from parasitic payload (cold),
#        the way a real timing DB separates graph from annotation.
#     2. Traversal is LEVELIZED, and fanins are drawn from a nearby 4096-node
#        window — so cold access has locality, not uniform randomness.
#     3. Corner 0 loads every parasitic; later corners touch only the active
#        cone and reuse the cached annotation. That is the one-time fault-in.
#     4. A 20% critical cone gets the full timing arc; the bulk stays cold.
#
# WHY THIS WORKLOAD AND NOT THE OTHERS
#   MEXT's own Installation Guide says the engine "predicts SEQUENCES of future
#   memory page accesses." Our earlier proxies (compute_mem, zipf_mem, the
#   cold_order ladder) picked cold pages UNIFORMLY AT RANDOM or by stride-1 —
#   neither is a sequence a netlist ever produces. Measured on those, the
#   predictor issued 8,176 predictions and we concluded it "barely engages."
#   That conclusion was WRONG: it was a property of our test, not of MEXT. On
#   this workload the same engine issued 14,275,591 predictions at a 62.6%
#   offset hit rate, with the training path running at 83.2%. If you benchmark
#   MEXT with a synthetic that lacks your customer's access STRUCTURE, you will
#   measure the predictor's worst case and report it as MEXT's performance.
#
# WHAT IT MEASURED (2026-08-08, this box, defaults below)
#   baseline  755 GB DRAM, MEXT off      28.74 / 29.16 / 29.17 s -> 29.16 s kept mean
#   mext5050  384 GB DRAM + 390 GB MEXT  42.02 / 41.75 s         -> 41.89 s
#   = 69.6% of pure-DRAM performance, 1.44x runtime.
#   Treat that as a FLOOR for one design point, not as "MEXT's number." See
#   09_sweep_sensitivity.sh: holding memory behaviour fixed and varying only
#   FLOPs-per-access moves the same experiment from a 13.8x LOSS to 98%.
#
# RUN LENGTH IS NOT A DETAIL — IT IS THE RESULT
#   Identical config, corners changed: 4 corners -> 0.05 s vs 12.01 s = 0.4%.
#   3000 corners -> 29.16 s vs 41.89 s = 69.6%. The ~26 GB fault-in is paid
#   ONCE. A short run measures the LOAD, not the tool. This script refuses to
#   run below MIN_CORNERS for exactly that reason.
#
# ALWAYS run under tmux. Same guard / proof / discard-#1 discipline as 04-08.
#
# Usage:  ./12_run_sta_ab.sh <baseline|mext5050> [runs]
# Env:
#   S_GB        total timing-DB footprint GB   (default 410)
#   NODES_M     timing nodes, millions         (default 20)
#   CORNERS     analysis corners               (default 3000)
#   THREADS                                    (default 64)
#   HOT_FRAC    critical-cone fraction         (default 0.20)
#   MIN_CORNERS refuse below this              (default 500; set 0 to override)
#   KEEP_FIRST  =1 keeps run #1 (needed to reproduce the published n=2 mean)

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [runs]}"
RUNS="${2:-3}"
S_GB="${S_GB:-410}"; NODES_M="${NODES_M:-20}"; CORNERS="${CORNERS:-3000}"
THREADS="${THREADS:-64}"; HOT_FRAC="${HOT_FRAC:-0.20}"
MIN_CORNERS="${MIN_CORNERS:-500}"; KEEP_FIRST="${KEEP_FIRST:-0}"
BIN="${HERE}/sta_mem"
mkdir -p "$OUTDIR"

# The run-length guard. A 4-corner run reports 0.4% and looks like a
# catastrophic MEXT failure; it is actually 0.05 s of analysis behind a
# one-time load. Refuse by default rather than let that number escape.
if [ "$MIN_CORNERS" -gt 0 ] && [ "$CORNERS" -lt "$MIN_CORNERS" ]; then
    die "CORNERS=${CORNERS} is below MIN_CORNERS=${MIN_CORNERS}.
        At this corner count the one-time fault-in dominates and the ratio you
        get is a LOAD measurement, not a steady-state result — 4 corners
        measures 0.4% on hardware that measures 69.6% at 3000.
        If you intend to measure the load phase deliberately, re-run with
        MIN_CORNERS=0 and label the number as load-dominated."
fi

build_if_stale "$BIN" "${HERE}/sta_mem.c" -lm
require_tmux "$@"

detect_mode
print_mode
guard_arm "$ARM"

# aimlstat REQUIRES root. Without it every counter reads 0 — which is
# indistinguishable from "the predictor did nothing," and is exactly how this
# study published a wrong conclusion once already. Decide up front whether we
# can read counters at all, and if not, say so loudly instead of recording 0.
AIMLSTAT="${AIMLSTAT:-/opt/mext/bin/aimlstat}"
AIML_OK=0
if [ "$ARM" = "mext5050" ]; then
    if [ ! -x "$AIMLSTAT" ]; then
        warn "aimlstat not found at ${AIMLSTAT} — predictor counters will NOT be recorded."
    elif sudo -n true 2>/dev/null; then
        AIML_OK=1
    else
        c_red "[WARN] passwordless sudo unavailable — aimlstat cannot be read."
        c_red "       Predictor counters will be recorded as 'unavailable', NOT as 0."
        c_red "       A 0 here would be indistinguishable from an idle predictor."
        c_red "       Run 'sudo -v' in this shell first if you want counters."
    fi
fi

# Read one counter by name. Prints nothing on failure — callers must treat an
# empty string as "unavailable", never as zero.
read_ctr() {
    sudo -n "$AIMLSTAT" 2>/dev/null | grep -m1 "$1" | grep -o '[0-9][0-9]*' | head -1 || true
}

if [ "$AIML_OK" = "1" ]; then
    # Clear immediately before the measured arm so the counters describe THIS
    # run and not everything since boot.
    sudo -n "$AIMLSTAT" --clear >/dev/null 2>&1 \
        || warn "aimlstat --clear failed; counters are cumulative since boot."
fi

STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUTDIR}/sta_${ARM}_${STAMP}.csv"
PROOF="$(capture_proof "sta" "$ARM" "$STAMP")"
write_manifest "${OUTDIR}/sta_${ARM}_manifest_${STAMP}.json" \
    "workload=sta" "arm=${ARM}" "runs=${RUNS}" "total_gb=${S_GB}" \
    "nodes_m=${NODES_M}" "corners=${CORNERS}" "threads=${THREADS}" \
    "hot_frac=${HOT_FRAC}" "keep_first=${KEEP_FIRST}"

echo "run,kept,time_s,nodes_per_s,parasitic_touches,cold_demand_GBps" > "$RESULT"
for i in $(seq 1 "$RUNS"); do
    # Run #1 is discarded as warm-up per MEXT's Testing Guide. The published
    # MEXT mean (41.89 s) averaged BOTH completed runs because the 3rd was lost
    # to the driver defect — set KEEP_FIRST=1 to reproduce that exactly.
    KEEP="yes"
    if [ "$i" -eq 1 ] && [ "$RUNS" -gt 1 ] && [ "$KEEP_FIRST" != "1" ]; then KEEP="no"; fi
    echo "--- run ${i}/${RUNS} (kept=${KEEP}) ---"
    if ! OUT=$("$BIN" "$S_GB" "$NODES_M" "$CORNERS" "$THREADS" "$HOT_FRAC" 2>&1); then
        c_red "[FAIL] run ${i} exited non-zero:"; echo "$OUT" | tail -5
        c_red "       If the box is now unresponsive this is likely the v1.1.0"
        c_red "       driver defect. Recover with: python remote/bmc.py cycle"
        echo "${i},FAILED,,,," >> "$RESULT"
        continue
    fi
    echo "$OUT" | tail -3
    T=$(printf '%s' "$OUT" | grep -o 'time_s=[0-9.]*'             | cut -d= -f2 || true)
    N=$(printf '%s' "$OUT" | grep -o 'nodes_per_s=[0-9.]*'        | cut -d= -f2 || true)
    P=$(printf '%s' "$OUT" | grep -o 'parasitic_touches=[0-9]*'   | cut -d= -f2 || true)
    C=$(printf '%s' "$OUT" | grep -o 'cold_demand_GBps=[0-9.]*'   | cut -d= -f2 || true)
    if [ -z "$T" ]; then
        warn "run ${i}: could not parse time_s from output"
        echo "${i},FAILED,,,," >> "$RESULT"
        continue
    fi
    echo "${i},${KEEP},${T},${N},${P},${C}" >> "$RESULT"
done

# Mean and spread over KEPT rows only, so the number printed here is the number
# you would quote.
awk -F, 'NR>1 && $2=="yes" && $3!="" {n++; s+=$3; if(mn==""||$3<mn)mn=$3; if($3>mx)mx=$3}
         END{ if(n>0) printf "\nKEPT runs: %d  mean=%.2f s  min=%.2f  max=%.2f  spread=%.2f%%\n",
                     n, s/n, mn, mx, (mx-mn)/(s/n)*100;
              else print "\nNo kept runs completed." }' "$RESULT"

if [ "$ARM" = "mext5050" ]; then
    PRED="$(read_ctr predictions_sent)"
    FOUND="$(read_ctr page_prediction_offset_found)"
    NOTF="$(read_ctr page_prediction_offset_not_found)"
    CTRF="${OUTDIR}/sta_${ARM}_predictor_${STAMP}.txt"
    {
        echo "# predictor counters, cleared immediately before this arm"
        if [ "$AIML_OK" != "1" ]; then
            echo "STATUS: UNAVAILABLE (no root). These are NOT zeros — they were never read."
        elif [ -z "$PRED" ]; then
            echo "STATUS: UNAVAILABLE (aimlstat produced no parsable counter)."
        else
            echo "STATUS: read OK"
            echo "predictions_sent                  ${PRED}"
            echo "page_prediction_offset_found      ${FOUND:-?}"
            echo "page_prediction_offset_not_found  ${NOTF:-?}"
            echo "# NOTE v1.1.0 runs the 'Transcend' predictor; sibyl_* counters are ALWAYS 0."
            echo "# NOTE do not run mext_ai_trace.sh near a timed run — line 1006 calls"
            echo "#      disable_ai_predictions() and you will silently measure MEXT with"
            echo "#      the predictor OFF."
        fi
    } | tee "$CTRF"
fi

echo "Saved: ${RESULT}"; echo "Proof: ${PROOF}"
