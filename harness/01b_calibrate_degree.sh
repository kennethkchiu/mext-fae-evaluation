#!/usr/bin/env bash
#
# 01b_calibrate_degree.sh — Calibrate GAPBS memory footprint via EDGE DEGREE (-k)
# at a FIXED scale, instead of vertex count (-g).
#
# WHY: GAPBS uses signed 32-bit NodeID. Scale 31 (2^31 vertices) overflows
# INT32_MAX and crashes. To grow memory past the scale-30 (~283GB) ceiling
# WITHOUT overflow, hold scale=30 and raise the average degree -k (default 16).
# Memory grows ~linearly with -k because edges dominate the CSR arrays.
#
# Usage:  ./01b_calibrate_degree.sh <scale> <k1> [k2 k3 ...]
#   e.g.  ./01b_calibrate_degree.sh 30 24 28 32
#
# Run in a high-memory mode (e.g. Memory-Doubling ~1.5TB) so calibration itself
# doesn't OOM. Pick the k whose peak RSS lands in your target band, then run the
# arms with:  export GRAPH_SCALE=30 GRAPH_DEGREE=<k>

set -euo pipefail

GAPBS_DIR="${GAPBS_DIR:-$HOME/gapbs}"
SCALE="${1:?usage: $0 <scale> <k1> [k2 ...]}"; shift
KS=("$@")
[ "${#KS[@]}" -ge 1 ] || { echo "give at least one -k value" >&2; exit 1; }
LOG="degree_calibration_$(date +%Y%m%d_%H%M%S).log"

cd "${GAPBS_DIR}"

echo "Degree calibration at scale=${SCALE} (build graph + 1 PageRank iter)" | tee "${LOG}"
echo "scale  k     peak_RSS_GB / outcome" | tee -a "${LOG}"

# Finding the memory ceiling means sweeping k upward UNTIL a run dies, so an
# OOM-kill is this script's expected terminating condition -- not an error. Under
# `set -euo pipefail` the child's exit 137 propagated out of the command
# substitution and killed the whole sweep at the first OOM, so the FAILED branch
# below was unreachable and every later k was silently lost. Capture the child's
# real status via a temp file (PIPESTATUS is not visible outside `$(...)`).
STATUS_FILE=$(mktemp)
trap 'rm -f "${STATUS_FILE}"' EXIT

for k in "${KS[@]}"; do
    RSS_KB=$( { /usr/bin/time -v ./pr -g "${SCALE}" -k "${k}" -n1 -i1 2>&1; \
                echo "$?" > "${STATUS_FILE}"; } \
              | awk '/Maximum resident set size/ {print $6}' )
    RC=$(cat "${STATUS_FILE}" 2>/dev/null || echo "?")

    if [ -z "${RSS_KB}" ]; then
        printf "%-6s %-5s %-22s\n" "${SCALE}" "${k}" "FAILED(rc=${RC})" | tee -a "${LOG}"
        continue
    fi
    RSS_GB=$(awk -v kb="${RSS_KB}" 'BEGIN {printf "%.1f", kb/1024/1024}')
    if [ "${RC}" != "0" ]; then
        # time -v still reports peak RSS for a killed child, but this k exceeded
        # the ceiling -- do not present it as a clean footprint measurement.
        printf "%-6s %-5s %-22s\n" "${SCALE}" "${k}" "OOM/rc=${RC} (peak ${RSS_GB})" | tee -a "${LOG}"
    else
        printf "%-6s %-5s %-22s\n" "${SCALE}" "${k}" "${RSS_GB}" | tee -a "${LOG}"
    fi
done

cat <<EOF | tee -a "${LOG}"

------------------------------------------------------------------
Pick the k whose peak RSS fits BETWEEN your 50/50 DRAM (~377GB) and
baseline DRAM (~755GB) -- target ~450-560GB so the baseline runs pure-DRAM
but the 50/50 arm forces the overflow through MEXT.

Then run both arms with, e.g.:
    export GRAPH_SCALE=${SCALE} GRAPH_DEGREE=<k>
    ./04_run_arm.sh baseline 3     # (in baseline mode)
    ./04_run_arm.sh mext5050 3     # (in 50/50 mode)
------------------------------------------------------------------
EOF
