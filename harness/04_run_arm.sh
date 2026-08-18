#!/usr/bin/env bash
#
# 04_run_arm.sh — Guarded A/B arm runner for the MEXT FAE demo.
#
# Enforces the "one variable only" rule from the MEXT Testing Guide by DETECTING
# the current memory mode and refusing to run if it doesn't match the arm you
# asked for. Captures proof (free -g, mext_status, /proc/cmdline) alongside the
# result CSV so every number is auditable.
#
# Two arms:
#   baseline  -> ALL DRAM, MEXT OFF   (mextd inactive, total == DRAM, ~755GB)
#   mext5050  -> 50/50, MEXT ON       (mextd active, DRAM ~= MEXT, total ~= baseline)
#
# It does NOT switch modes (that needs reboots). It runs the workload in the
# CURRENT mode after confirming that mode is correct for the arm. Use the
# printed runbook to switch modes between arms.
#
# Usage:
#   ./04_run_arm.sh baseline   [runs]
#   ./04_run_arm.sh mext5050   [runs]
#
# Env (same as 02_run_ab_test.sh): GRAPH_SCALE, GRAPH_FILE, KERNEL, GAPBS_DIR, OUTDIR

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [runs]}"
RUNS="${2:-3}"
mkdir -p "$OUTDIR"

require_tmux "$@"

# Detection and the arm guard live in _lib.sh so 04/05/06/07 all enforce the
# SAME rules. They had drifted: only 04 checked the DRAM/MEXT ratio, and its
# unit parsing dropped TB/GB suffixes, so "1.5 TB" of MEXT memory read as 1 and
# a Memory-Doubling box passed the baseline "MEXT is off" guard.
detect_mode
echo "   requested arm     : ${ARM}"
print_mode
guard_arm "$ARM"

info "Capturing proof and running workload."

# --- Capture proof + manifest ---------------------------------------------
STAMP="$(date +%Y%m%d_%H%M%S)"
PROOF="$(capture_proof "gapbs" "$ARM" "$STAMP")"
info "Proof saved: ${PROOF}"
write_manifest "${OUTDIR}/gapbs_${ARM}_manifest_${STAMP}.json"     "workload=gapbs" "arm=${ARM}" "runs=${RUNS}"     "kernel_name=${KERNEL:-pr}" "graph_scale=${GRAPH_SCALE:-30}" "graph_degree=${GRAPH_DEGREE:-}"

# --- Run the workload (delegates to 02_run_ab_test.sh) ---------------------
echo "Handing off to 02_run_ab_test.sh ..."
exec "${HERE}/02_run_ab_test.sh" "${ARM}" "${RUNS}"
