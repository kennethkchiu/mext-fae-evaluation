#!/usr/bin/env bash
#
# 13_run_primesim_ab.sh — Guarded runner for the PrimeSim/HSPICE transient workload.
#
# COMPANION TO 12_run_sta_ab.sh. Run whichever matches the customer's tool.
#
#   12_run_sta_ab.sh      PrimeTime / Tempus — levelized graph, multi-corner reuse,
#                         FIXED critical cone, cold tier = parasitics.
#   13_run_primesim_ab.sh PrimeSim / HSPICE  — Newton-Raphson solve per timestep,
#                         MIGRATING active window, cold tier = waveform history
#                         and quiescent subcircuits.
#
# WHY BOTH EXIST
#   These are different memory shapes and MEXT behaves differently on them. STA
#   re-walks the same graph, so the hot set settles and stays put. A transient
#   run's active window MOVES through the design as signals propagate, so MEXT
#   must keep re-tiering. Do not assume a result from one transfers to the other.
#
# WHAT MAKES THIS A FAIR TEST
#   The cold tier is two things a real simulator genuinely leaves cold:
#     - waveform history — append-only, sequential, never re-read until
#       post-processing. On a long transient this is the largest allocation.
#     - quiescent subcircuit state — resident, touched only when that block
#       becomes active.
#   Both have STRUCTURE. That matters: MEXT predicts SEQUENCES, so a uniformly
#   random cold stream measures its worst case and tells you nothing. See the
#   withdrawn stride-1 result in RESULTS_LOG.md.
#
# RUN LENGTH IS NOT A DETAIL
#   Same as STA: the one-time fault-in is paid ONCE. Too few timesteps and you
#   are timing the load, not the simulation. This script refuses below
#   MIN_STEPS for that reason.
#
# ALWAYS run under tmux. Same guard / proof / discard-#1 discipline as 04-08, 12.
#
# Usage:  ./13_run_primesim_ab.sh <baseline|mext5050> [runs]
# Env:
#   P_GB        total footprint GB              (default 410)
#   DEV_M       devices, millions               (default 40)
#   STEPS       transient timesteps             (default 3000)
#   THREADS                                     (default 64)
#   ACT_FRAC    active window fraction          (default 0.15)
#   NEWTON      NR iterations per timestep      (default 4)
#   MIN_STEPS   refuse below this               (default 500; set 0 to override)
#   KEEP_FIRST  =1 keeps run #1

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [runs]}"
RUNS="${2:-3}"
P_GB="${P_GB:-410}"; DEV_M="${DEV_M:-40}"; STEPS="${STEPS:-3000}"
THREADS="${THREADS:-64}"; ACT_FRAC="${ACT_FRAC:-0.15}"; NEWTON="${NEWTON:-4}"
MIN_STEPS="${MIN_STEPS:-500}"; KEEP_FIRST="${KEEP_FIRST:-0}"
BIN="${HERE}/primesim_mem"
mkdir -p "$OUTDIR"

if [ "$MIN_STEPS" -gt 0 ] && [ "$STEPS" -lt "$MIN_STEPS" ]; then
    die "STEPS=${STEPS} is below MIN_STEPS=${MIN_STEPS}.
        At this step count the one-time fault-in dominates and the ratio you get
        is a LOAD measurement, not a steady-state result. A real transient runs
        for hours over a database loaded once.
        If you intend to measure the load phase deliberately, re-run with
        MIN_STEPS=0 and label the number as load-dominated."
fi

build_if_stale "$BIN" "${HERE}/primesim_mem.c" -lm
require_tmux "$@"

detect_mode
print_mode
guard_arm "$ARM"

# aimlstat REQUIRES root. Without it every counter reads 0 — indistinguishable
# from "the predictor did nothing", which is how this study published a wrong
# conclusion once already. Never record a silent 0.
AIMLSTAT="${AIMLSTAT:-/opt/mext/bin/aimlstat}"
AIML_OK=0
if [ "$ARM" = "mext5050" ]; then
    if [ ! -x "$AIMLSTAT" ]; then
        warn "aimlstat not found at ${AIMLSTAT} — predictor counters will NOT be recorded."
    elif sudo -n true 2>/dev/null; then
        AIML_OK=1
    else
        c_red "[WARN] passwordless sudo unavailable — aimlstat cannot be read."
        c_red "       Counters will be recorded as 'unavailable', NOT as 0."
        c_red "       Run 'sudo -v' in this shell first if you want counters."
    fi
fi

read_ctr() {
    sudo -n "$AIMLSTAT" 2>/dev/null | grep -m1 "$1" | grep -o '[0-9][0-9]*' | head -1 || true
}

if [ "$AIML_OK" = "1" ]; then
    sudo -n "$AIMLSTAT" --clear >/dev/null 2>&1 \
        || warn "aimlstat --clear failed; counters are cumulative since boot."
fi

STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUTDIR}/primesim_${ARM}_${STAMP}.csv"
PROOF="$(capture_proof "primesim" "$ARM" "$STAMP")"
write_manifest "${OUTDIR}/primesim_${ARM}_manifest_${STAMP}.json" \
    "workload=primesim" "arm=${ARM}" "runs=${RUNS}" "total_gb=${P_GB}" \
    "devices_m=${DEV_M}" "timesteps=${STEPS}" "threads=${THREADS}" \
    "active_frac=${ACT_FRAC}" "newton=${NEWTON}" "keep_first=${KEEP_FIRST}"

echo "run,kept,time_s,timesteps_per_s,device_evals_per_s,cold_demand_GBps" > "$RESULT"
for i in $(seq 1 "$RUNS"); do
    KEEP="yes"
    if [ "$i" -eq 1 ] && [ "$RUNS" -gt 1 ] && [ "$KEEP_FIRST" != "1" ]; then KEEP="no"; fi
    echo "--- run ${i}/${RUNS} (kept=${KEEP}) ---"
    if ! OUT=$("$BIN" "$P_GB" "$DEV_M" "$STEPS" "$THREADS" "$ACT_FRAC" "$NEWTON" 2>&1); then
        c_red "[FAIL] run ${i} exited non-zero:"; echo "$OUT" | tail -5
        c_red "       If the box is now unresponsive this is likely the v1.1.0"
        c_red "       driver defect. Recover with: python remote/bmc.py cycle"
        echo "${i},FAILED,,,," >> "$RESULT"
        continue
    fi
    echo "$OUT" | tail -2
    T=$(printf '%s' "$OUT" | grep -o 'time_s=[0-9.]*'               | cut -d= -f2 || true)
    S=$(printf '%s' "$OUT" | grep -o 'timesteps_per_s=[0-9.]*'      | cut -d= -f2 || true)
    E=$(printf '%s' "$OUT" | grep -o 'device_evals_per_s=[0-9.]*'   | cut -d= -f2 || true)
    C=$(printf '%s' "$OUT" | grep -o 'cold_demand_GBps=[0-9.]*'     | cut -d= -f2 || true)
    if [ -z "$T" ]; then
        warn "run ${i}: could not parse time_s from output"
        echo "${i},FAILED,,,," >> "$RESULT"
        continue
    fi
    echo "${i},${KEEP},${T},${S},${E},${C}" >> "$RESULT"
done

awk -F, 'NR>1 && $2=="yes" && $3!="" {n++; s+=$3; if(mn==""||$3<mn)mn=$3; if($3>mx)mx=$3}
         END{ if(n>0) printf "\nKEPT runs: %d  mean=%.2f s  min=%.2f  max=%.2f  spread=%.2f%%\n",
                     n, s/n, mn, mx, (mx-mn)/(s/n)*100;
              else print "\nNo kept runs completed." }' "$RESULT"

if [ "$ARM" = "mext5050" ]; then
    PRED="$(read_ctr predictions_sent)"
    FOUND="$(read_ctr page_prediction_offset_found)"
    NOTF="$(read_ctr page_prediction_offset_not_found)"
    CTRF="${OUTDIR}/primesim_${ARM}_predictor_${STAMP}.txt"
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
