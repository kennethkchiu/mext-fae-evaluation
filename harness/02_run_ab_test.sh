#!/usr/bin/env bash
#
# 02_run_ab_test.sh — Repeatable baseline-vs-MEXT A/B test for the FAE lab.
#
# Implements the MEXT Testing Guide methodology (June 2026, p.4):
#   * change ONE variable only (memory composition); everything else identical
#   * run >= 2 times, DISCARD run #1 (removes disk/network warm-up noise)
#   * capture results to compare baseline vs MEXT
#
# This script runs the SAME GAPBS job N times in the CURRENT memory mode and logs
# elapsed time + peak RSS. You run it once per mode, then compare with 03_compare.sh.
#
# It does NOT change MEXT modes itself (that needs limit_memory.sh + mextd.conf +
# reboot per the guides). It just labels and records the run for whatever mode the
# box is currently in.
#
# Usage:
#   ./02_run_ab_test.sh <mode_label> [runs]
#     mode_label : free text tag, e.g. baseline_755 | mext_5050 | mext_double
#     runs       : total executions (default 3; run #1 always discarded)
#
# Optional env:
#   GRAPH_SCALE   Kronecker scale (default 30). Set from 01_calibrate results.
#   GRAPH_FILE    Pre-generated graph (.sg) to reuse instead of regenerating.
#   KERNEL        pr | bfs | cc | bc  (default pr)
#   PIN_NODE      numactl --cpunodebind/--membind node (default: unset = no pin)

set -euo pipefail

GAPBS_DIR="${GAPBS_DIR:-$HOME/gapbs}"
MODE="${1:?usage: $0 <mode_label> [runs]}"
RUNS="${2:-3}"
GRAPH_SCALE="${GRAPH_SCALE:-30}"
KERNEL="${KERNEL:-pr}"
OUTDIR="${OUTDIR:-$HOME/mext_results}"
STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUTDIR}/${MODE}_${KERNEL}_${STAMP}.csv"

mkdir -p "${OUTDIR}"
cd "${GAPBS_DIR}"

# Build the kernel arg: reuse a graph file if provided, else generate by scale.
# GRAPH_DEGREE (-k, default GAPBS=16) grows memory WITHOUT raising vertex count.
# Use this instead of scale>=31, which overflows GAPBS's 32-bit NodeID.
if [ -n "${GRAPH_FILE:-}" ]; then
    GARG="-f ${GRAPH_FILE}"
else
    GARG="-g ${GRAPH_SCALE}"
    [ -n "${GRAPH_DEGREE:-}" ] && GARG="${GARG} -k ${GRAPH_DEGREE}"
fi

PIN=""
if [ -n "${PIN_NODE:-}" ]; then
    PIN="numactl --cpunodebind=${PIN_NODE} --membind=${PIN_NODE}"
fi

echo "=================================================================="
echo " MEXT A/B run"
echo "   mode label : ${MODE}"
echo "   kernel     : ${KERNEL}"
echo "   graph      : ${GARG}"
echo "   runs       : ${RUNS} (run #1 discarded per Testing Guide)"
echo "   result csv : ${RESULT}"
echo "=================================================================="

# Snapshot memory composition + MEXT status for the record
echo "----- free -g (start) -----"
free -g
if [ -x /opt/mext/bin/mext_status.sh ]; then
    echo "----- mext_status.sh (start) -----"
    /opt/mext/bin/mext_status.sh || true
fi

echo "run,kept,elapsed_s,peak_rss_gb,exit_code,status" > "${RESULT}"

for i in $(seq 1 "${RUNS}"); do
    KEEP="yes"; [ "${i}" -eq 1 ] && KEEP="no(warmup)"
    echo "--- run ${i}/${RUNS} (kept=${KEEP}) ---"

    # -n1 = one trial inside the kernel; we drive repetition ourselves for clean labeling.
    # RC must be reset each iteration or a stale non-zero leaks into later runs.
    # An OOM-kill is an EXPECTED outcome (it IS the result for the half-DRAM control),
    # so do not let set -e abort before the row is written.
    RC=0
    METRICS=$(LC_ALL=C /usr/bin/time -v ${PIN} ./${KERNEL} ${GARG} -n1 2>&1) || RC=$?

    ELAPSED=$(echo "${METRICS}" | awk -F': ' '/Elapsed \(wall clock\)/ {print $2}')
    # Convert h:mm:ss or mm:ss to seconds
    ELAPSED_S=$(echo "${ELAPSED}" | awk -F: '{ if (NF==3) print $1*3600+$2*60+$3; else if (NF==2) print $1*60+$2; else print $1 }')
    RSS_KB=$(echo "${METRICS}" | awk '/Maximum resident set size/ {print $6}')

    # Pass values as awk VARIABLES, never interpolated into the program text.
    # The old form built `printf "%.1f", /1024/1024` when RSS_KB was empty, which
    # awk parses as a regex match and happily prints 1024.0 -- a fabricated
    # "1024 GB peak RSS" row on a 755 GB box that 03_compare.sh then averaged.
    if printf '%s' "${RSS_KB}" | grep -Eq '^[0-9]+$'; then
        RSS_GB=$(awk -v kb="${RSS_KB}" 'BEGIN {printf "%.1f", kb/1024/1024}')
    else
        RSS_GB=""
        [ "${RC}" -eq 0 ] && echo "    [WARN] could not parse peak RSS from 'time -v' output" >&2
    fi
    [ -n "${ELAPSED_S}" ] || ELAPSED_S=""

    case "${RC}" in
        0)       STATUS_S="ok" ;;
        137|139) STATUS_S="oom" ;;
        *)       STATUS_S="error" ;;
    esac

    if [ "${STATUS_S}" != "ok" ]; then
        echo "    run FAILED rc=${RC} (${STATUS_S}) - recording the row and continuing"
        # For the OOM control this IS the evidence; capture it while it is fresh.
        dmesg 2>/dev/null | grep -iE "killed process|out of memory" | tail -5 \
            > "${OUTDIR}/$(basename "${RESULT}" .csv)_run${i}_oom.txt" || true
    else
        echo "    elapsed=${ELAPSED_S}s  peak_rss=${RSS_GB}GB"
    fi
    echo "${i},${KEEP},${ELAPSED_S},${RSS_GB},${RC},${STATUS_S}" >> "${RESULT}"
done

echo "----- free -g (end) -----"
free -g

echo ""
echo "Saved: ${RESULT}"
echo "Run this same script in each memory mode, then: ./03_compare.sh ${OUTDIR}"
