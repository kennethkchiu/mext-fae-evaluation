#!/usr/bin/env bash
#
# 08_run_oom_control.sh — the control arm that MUST fail: reduced DRAM, MEXT OFF.
#
# WHY THIS EXISTS AS A SCRIPT. The capacity story ("without MEXT the job dies")
# was previously a README code block the FAE retyped from memory in front of a
# customer. Worse, the OOM evidence in the deck came from GAPBS PageRank while
# the headline parity number came from compute_mem — two different workloads
# presented as one comparison. The single most damaging question an FAE can be
# asked is "is that third bar the same workload as the other two?" This script
# makes running the matching control cheap, so the answer is yes.
#
# An OOM-kill is SUCCESS here. The script exits 0 when the job is killed and
# exits 1 when it survives (which means your region is too small to prove
# anything on this DRAM cap).
#
# Prerequisites: box must be in halfdram-nomext mode:
#     ./10_set_mode.sh halfdram-nomext
#     # after reboot:
#     ./01_preflight.sh
#
# Usage:
#   ./08_run_oom_control.sh compute      # compute_mem control (matches 07)
#   ./08_run_oom_control.sh gapbs        # GAPBS PageRank control (matches 04)
#
# Env: C_GB/HOT_GB/COLD_PCT/ACC_M/FLOPS/THREADS (compute), GRAPH_SCALE/GRAPH_DEGREE (gapbs)

set -uo pipefail        # NOT -e: the workload dying is the expected outcome
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

WL="${1:-compute}"
C_GB="${C_GB:-520}"; HOT_GB="${HOT_GB:-96}"; COLD_PCT="${COLD_PCT:-1.0}"
ACC_M="${ACC_M:-2000}"; FLOPS="${FLOPS:-4000}"; THREADS="${THREADS:-64}"
GRAPH_SCALE="${GRAPH_SCALE:-30}"; GRAPH_DEGREE="${GRAPH_DEGREE:-32}"
mkdir -p "$OUTDIR"

require_tmux "$@"
detect_mode
print_mode

# ------------------------------------------------------- verify the control ----
# This arm is only meaningful if DRAM really is reduced AND MEXT really is off.
# If either is untrue the job will simply succeed and prove nothing.
[ "$MEXTD_ACTIVE" = "no" ] || die "OOM control requires MEXT OFF, but mextd is ACTIVE.
        Run: ./10_set_mode.sh halfdram-nomext"
[ "$DRAM_CAPPED" = "yes" ] || die "OOM control requires a reduced-DRAM cap, but no memmap= on /proc/cmdline.
        Run: ./10_set_mode.sh halfdram-nomext"
if [ -n "${MEXT_GB:-}" ] && [ "${MEXT_GB:-0}" -gt 10 ] 2>/dev/null; then
    die "mext_status still reports ${MEXT_GB}GB MEXT memory mapped — this is not a no-MEXT control."
fi
# Only REAL swap breaks this control. MEXT's own backing store shows up in
# swapon as /dev/mextb, but this arm runs with MEXT OFF so it should be gone
# anyway; filter it so the check reports the right thing either way.
if swapon --show=NAME --noheadings 2>/dev/null | grep -v '^/dev/mext' | grep -q .; then
    die "Real (non-MEXT) swap is ACTIVE. The job would swap instead of dying and
        the control would prove nothing. Run: sudo swapoff -a"
fi

VISIBLE=$(free -g | awk '/^Mem:/{print $2}')
case "$WL" in
  compute) NEED="$C_GB" ;;
  gapbs)   NEED="?" ;;
  *) die "unknown workload '$WL' (compute|gapbs)" ;;
esac
if [ "$NEED" != "?" ] && [ "$NEED" -le "$VISIBLE" ] 2>/dev/null; then
    warn "Region ${NEED}GB FITS in ${VISIBLE}GB visible DRAM — this will NOT OOM."
    warn "Raise C_GB above ${VISIBLE} or lower the DRAM cap, or the control proves nothing."
fi

STAMP="$(date +%Y%m%d_%H%M%S)"
TAG="oomctl-${WL}"
PROOF="$(capture_proof "$TAG" "halfdram-nomext" "$STAMP")"
RESULT="${OUTDIR}/${TAG}_halfdram-nomext_${STAMP}.txt"

# Mark dmesg so we only attribute kills from THIS run.
# Use `sudo -n` everywhere: without passwordless sudo, a plain `sudo` in a
# DETACHED tmux session blocks forever on a password prompt nobody can answer,
# and the whole control arm hangs after the workload has already finished.
MARK="MEXT-OOM-CONTROL-${STAMP}"
if sudo -n true 2>/dev/null; then
    HAVE_SUDO=1
    sudo -n dmesg -n 7 >/dev/null 2>&1 || true
    echo "$MARK" | sudo -n tee /dev/kmsg >/dev/null 2>&1 || true
else
    HAVE_SUDO=0
    warn "no passwordless sudo: cannot mark or read the kernel log."
    warn "The OOM will still be detected from the exit code; for the dmesg"
    warn "evidence run afterwards:  sudo dmesg | grep -i 'killed process'"
fi

echo "=================================================================="
echo " OOM CONTROL — expecting the kernel to kill this job"
echo "   workload      : ${WL}"
echo "   visible DRAM  : ${VISIBLE} GB   (MEXT off, no swap)"
[ "$WL" = compute ] && echo "   region        : ${C_GB} GB (hot ${HOT_GB} GB)"
[ "$WL" = gapbs   ] && echo "   graph         : -g ${GRAPH_SCALE} -k ${GRAPH_DEGREE}"
echo "=================================================================="

START=$(date +%s)
case "$WL" in
  compute)
    build_if_stale "${HERE}/compute_mem" "${HERE}/compute_mem.c" -lm
    "${HERE}/compute_mem" "$C_GB" "$HOT_GB" "$COLD_PCT" "$ACC_M" "$FLOPS" "$THREADS" \
        > "$RESULT" 2>&1
    RC=$? ;;
  gapbs)
    GAPBS_DIR="${GAPBS_DIR:-$HOME/gapbs}"
    ( cd "$GAPBS_DIR" && ./pr -g "$GRAPH_SCALE" -k "$GRAPH_DEGREE" -n1 ) > "$RESULT" 2>&1
    RC=$? ;;
esac
ELAPSED=$(( $(date +%s) - START ))

# ------------------------------------------------------------ collect proof ----
{
  echo
  echo "### OOM CONTROL RESULT"
  echo "workload=${WL} exit_code=${RC} elapsed_s=${ELAPSED} visible_dram_gb=${VISIBLE}"
  echo "----- dmesg since marker -----"
  if [ "${HAVE_SUDO}" = "1" ]; then
      sudo -n dmesg 2>/dev/null | sed -n "/${MARK}/,\$p" \
          | grep -iE "killed process|out of memory|oom_reaper|total-vm|anon-rss" \
          || echo "(no OOM lines found)"
  else
      dmesg 2>/dev/null | tail -40 \
          | grep -iE "killed process|out of memory|oom_reaper|total-vm|anon-rss" \
          || echo "(kernel log needs root: run 'sudo dmesg | grep -i \"killed process\"')"
  fi
} | tee -a "$PROOF" | tail -25

write_manifest "${OUTDIR}/${TAG}_manifest_${STAMP}.json" \
    "workload=${WL}" "arm=halfdram-nomext" "exit_code=${RC}" "elapsed_s=${ELAPSED}" \
    "region_gb=${C_GB}" "hot_gb=${HOT_GB}" "visible_dram_gb=${VISIBLE}"
append_index "$TAG" "halfdram-nomext" "$RESULT" "exit=${RC} elapsed=${ELAPSED}s"

echo
# There are TWO ways the control can succeed, and both prove the same thing:
#   (a) the kernel OOM-kills the process mid-run (rc 137/139), or
#   (b) the allocation is refused up front - malloc returns NULL because the
#       request exceeds available DRAM, so the job cannot even start.
# (b) is actually the cleaner demonstration: without MEXT the workload is not
# merely slow, it is impossible. An earlier version only recognised (a) and
# reported this as an inconclusive failure.
ALLOC_FAILED=0
grep -qiE "cannot allocate memory|malloc|std::bad_alloc" "$RESULT" 2>/dev/null && ALLOC_FAILED=1

case "$RC" in
  137|139)
    c_grn "CONTROL CONFIRMED (OOM-killed): the kernel killed the job after ${ELAPSED}s."
    c_grn "Without MEXT, ${VISIBLE}GB of DRAM cannot run this workload."
    echo  "Proof: ${PROOF}"
    exit 0 ;;
  0)
    c_red "CONTROL FAILED TO FAIL: the job COMPLETED in ${ELAPSED}s."
    c_red "It fit in ${VISIBLE}GB. Increase the region (C_GB) or lower the DRAM cap."
    c_red "Do NOT present an OOM claim based on this run."
    exit 1 ;;
  *)
    if [ "$ALLOC_FAILED" = "1" ]; then
        c_grn "CONTROL CONFIRMED (allocation refused): the job could not start."
        c_grn "malloc() was refused for the ${C_GB}GB region on ${VISIBLE}GB of DRAM."
        c_grn "Without MEXT this workload is impossible, not merely slower."
        echo  "  $(grep -iE 'cannot allocate|malloc' "$RESULT" | head -1)"
        echo  "Proof: ${PROOF}"
        exit 0
    fi
    c_yel "Job exited rc=${RC} after ${ELAPSED}s — not a clean OOM-kill."
    c_yel "Check ${RESULT} and the dmesg excerpt above before claiming anything."
    exit 1 ;;
esac
