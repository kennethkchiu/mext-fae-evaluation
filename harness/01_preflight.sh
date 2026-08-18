#!/usr/bin/env bash
#
# 01_preflight.sh — verify the box is in a valid, comparable state before an arm.
#
# Everything that makes an A/B result trustworthy — Secure Boot off, no swap,
# THP=madvise, isolcpus, nvme_core.multipath=N, mextd state, NVMe health, free
# disk for results — was previously verified once by hand and written into
# RESULTS_LOG.md as prose bullets. After every reboot (i.e. before every arm)
# none of it was re-checked. A silently re-enabled swap file changes the numbers
# and nothing in the harness would notice.
#
# Run this after every reboot, before every arm.
#
# Usage:
#   ./01_preflight.sh                 # report only
#   ./01_preflight.sh baseline        # also assert the box matches that arm
#   ./01_preflight.sh mext5050
#
# Exit codes: 0 = all good (WARN/SKIP allowed) ; 1 = at least one FAIL.
#
# Results are three-state on purpose:
#   PASS  the condition is satisfied
#   FAIL  the condition is violated and WILL affect results  -> gates
#   WARN  suboptimal but the run is still interpretable      -> does not gate
#   SKIP  could not check (tool missing / needs root / N/A)  -> does not gate
# A check that cannot run must not masquerade as a check that passed.

set -uo pipefail       # NOT -e: a failing probe must record a result, not abort
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:-}"
NFAIL=0; NWARN=0; NSKIP=0
JSON="${OUTDIR}/preflight_$(date +%Y%m%d_%H%M%S).json"
ROWS=()

chk() { # chk <state> <name> <detail>
    local st="$1" name="$2" detail="$3"
    case "$st" in
        PASS) printf '  \033[32m%-5s\033[0m %-26s %s\n' "PASS" "$name" "$detail" ;;
        FAIL) printf '  \033[31m%-5s\033[0m %-26s %s\n' "FAIL" "$name" "$detail"; NFAIL=$((NFAIL+1)) ;;
        WARN) printf '  \033[33m%-5s\033[0m %-26s %s\n' "WARN" "$name" "$detail"; NWARN=$((NWARN+1)) ;;
        SKIP) printf '  %-5s %-26s %s\n'                 "SKIP" "$name" "$detail"; NSKIP=$((NSKIP+1)) ;;
    esac
    ROWS+=("{\"check\":\"${name}\",\"state\":\"${st}\",\"detail\":\"$(printf '%s' "$detail" | sed 's/"/\\"/g')\"}")
}

echo "=================================================================="
echo " MEXT FAE preflight — $(hostname) — $(date -u)"
echo "=================================================================="

# ------------------------------------------------------------- platform ----
echo; echo "Platform"
chk PASS "kernel"        "$(uname -r)"
chk PASS "cpu"           "$(awk -F: '/model name/{print $2; exit}' /proc/cpuinfo | sed 's/^ *//')"
NPROC=$(nproc)
chk PASS "cpus online"   "${NPROC}"

if grep -qE '\bavx\b' /proc/cpuinfo && grep -q constant_tsc /proc/cpuinfo; then
    chk PASS "avx + constant_tsc" "present (MEXT requirement)"
else
    chk FAIL "avx + constant_tsc" "MISSING — MEXT requires both"
fi

# --------------------------------------------------------- boot settings ----
echo; echo "Boot / kernel settings"
CMDLINE="$(cat /proc/cmdline)"

if command -v mokutil >/dev/null 2>&1; then
    SB="$(mokutil --sb-state 2>&1 || true)"
    case "$SB" in
        *disabled*)  chk PASS "secure boot" "disabled" ;;
        *enabled*)   chk FAIL "secure boot" "ENABLED — MEXT driver will not load" ;;
        *)           chk SKIP "secure boot" "cannot determine (${SB%%$'\n'*})" ;;
    esac
else
    chk SKIP "secure boot" "mokutil not installed"
fi

case "$CMDLINE" in
    *isolcpus=*) chk PASS "isolcpus"  "$(grep -oE 'isolcpus=[^ ]+' <<<"$CMDLINE")" ;;
    *)           chk WARN "isolcpus"  "not set — MEXT engine cores not isolated" ;;
esac
case "$CMDLINE" in
    *nvme_core.multipath=N*) chk PASS "nvme multipath" "disabled (nvme_core.multipath=N)" ;;
    *)                       chk WARN "nvme multipath" "nvme_core.multipath=N not on cmdline" ;;
esac
if grep -q 'memmap=' <<<"$CMDLINE"; then
    chk PASS "memmap DRAM cap" "$(grep -oE 'memmap=[^ ]+' <<<"$CMDLINE" | tr '\n' ' ')"
else
    chk PASS "memmap DRAM cap" "none (uncapped / full DRAM)"
fi

# ---------------------------------------------------------------- memory ----
echo; echo "Memory"
TOT=$(free -g | awk '/^Mem:/{print $2}')
chk PASS "total visible" "${TOT} GB"

# MEXT registers its own backing store as a swap device (/dev/mextb) even though
# the kernel reports SwapTotal=0 for it. That is MEXT working as designed, NOT
# an OS swapfile, and it must not fail the check — otherwise every MEXT arm is
# rejected. Only REAL swap invalidates the OOM control, so filter /dev/mext*.
REAL_SWAP=$(swapon --show=NAME --noheadings 2>/dev/null | grep -vc '^/dev/mext' || true)
MEXT_SWAP=$(swapon --show=NAME --noheadings 2>/dev/null | grep -c  '^/dev/mext' || true)
SWAPTOTAL_KB=$(awk '/^SwapTotal:/{print $2}' /proc/meminfo 2>/dev/null)
if [ "${REAL_SWAP:-0}" -eq 0 ]; then
    if [ "${MEXT_SWAP:-0}" -gt 0 ]; then
        chk PASS "swap" "no OS swap; ${MEXT_SWAP} MEXT device (SwapTotal=${SWAPTOTAL_KB:-?} kB) - expected"
    else
        chk PASS "swap" "none (required - real swap invalidates the OOM control)"
    fi
else
    chk FAIL "swap" "${REAL_SWAP} NON-MEXT swap device(s) ACTIVE - disable with 'sudo swapoff -a'"
fi

THPF=/sys/kernel/mm/transparent_hugepage/enabled
if [ -r "$THPF" ]; then
    THP=$(grep -oE '\[[a-z]+\]' "$THPF" | tr -d '[]')
    case "$THP" in
        madvise) chk PASS "transparent hugepages" "madvise (recommended)" ;;
        never)   chk WARN "transparent hugepages" "never — MEXT guidance is madvise" ;;
        *)       chk WARN "transparent hugepages" "${THP} — MEXT guidance is madvise" ;;
    esac
else
    chk SKIP "transparent hugepages" "$THPF unreadable"
fi

# ------------------------------------------------------------------ MEXT ----
echo; echo "MEXT"
detect_mode
# `systemctl list-unit-files | grep -q` exits non-zero under pipefail when
# systemctl writes to a closed pipe after grep -q short-circuits, so this
# reported "not installed" on a box where mextd was demonstrably running.
# Capture first, then match.
UNITS="$(systemctl list-unit-files --no-pager 2>/dev/null || true)"
if printf '%s' "$UNITS" | grep -q '^mextd'; then
    MEXTD_ENABLED="$(systemctl is-enabled mextd 2>/dev/null || echo unknown)"
    chk PASS "mextd unit" "installed; active=${MEXTD_ACTIVE}, boot=${MEXTD_ENABLED}"
else
    chk WARN "mextd unit" "not installed - baseline-only box?"
fi
if [ -x "$MEXT_STATUS" ]; then
    chk PASS "mext_status.sh" "DRAM=${DRAM_GB:-?}GB MEXT=${MEXT_GB:-?}GB"
else
    chk SKIP "mext_status.sh" "${MEXT_STATUS} not executable"
fi

# ------------------------------------------------------------------ NVMe ----
echo; echo "NVMe backing store"
if command -v nvme >/dev/null 2>&1; then
    NLIST=$(nvme list 2>/dev/null | tail -n +3 | wc -l)
    [ "$NLIST" -gt 0 ] && chk PASS "nvme devices" "${NLIST} present" \
                       || chk WARN "nvme devices" "none listed"
else
    chk SKIP "nvme devices" "nvme-cli not installed"
fi
# SMART wear is the number that matters over a long evaluation — MEXT writes
# continuously to this drive and endurance is a real customer question.
if command -v smartctl >/dev/null 2>&1; then
    # Do not hard-code nvme1n1 - MEXT claims whichever device mextd.conf names
    # (by WWN on this box, which came up as nvme2n1). Resolve it: explicit
    # override, else the largest NVMe namespace that has no partitions (MEXT
    # takes the whole device), else give up rather than report on the wrong drive.
    DEV="${MEXT_NVME:-}"
    if [ -z "$DEV" ]; then
        DEV=$(lsblk -dnp -o NAME,SIZE,TYPE 2>/dev/null \
              | awk '$3=="disk" && $1 ~ /nvme/ {print $1}' \
              | while read -r d; do
                    # skip any device that has partitions (i.e. the OS disk)
                    [ "$(lsblk -n "$d" 2>/dev/null | wc -l)" -le 1 ] && echo "$d"
                done | head -1)
    fi
    if [ -n "$DEV" ] && [ -e "$DEV" ]; then
        SM=$(sudo -n smartctl -A "$DEV" 2>/dev/null || true)
        if [ -n "$SM" ]; then
            USED=$(awk '/Percentage Used/{print $NF}' <<<"$SM")
            ERRS=$(awk '/Media and Data Integrity Errors/{print $NF}' <<<"$SM")
            chk PASS "smart ${DEV}" "used=${USED:-?}% media_errors=${ERRS:-?}"
            [ "${ERRS:-0}" = "0" ] || chk FAIL "smart media errors" "${ERRS} — drive is degrading"
        else
            chk SKIP "smart ${DEV}" "needs root (passwordless sudo unavailable)"
        fi
    else
        chk SKIP "smart" "no unpartitioned NVMe found (set MEXT_NVME=/dev/nvmeXn1)"
    fi
else
    chk SKIP "smart" "smartmontools not installed"
fi

# ------------------------------------------------------------- workspace ----
echo; echo "Workspace"
mkdir -p "$OUTDIR" 2>/dev/null
AVAIL=$(df -BG --output=avail "$OUTDIR" 2>/dev/null | tail -1 | tr -dc '0-9')
if [ -n "$AVAIL" ] && [ "$AVAIL" -ge 5 ]; then
    chk PASS "results space" "${AVAIL} GB free at ${OUTDIR}"
else
    chk WARN "results space" "${AVAIL:-?} GB free at ${OUTDIR}"
fi
[ -n "${TMUX:-}" ] && chk PASS "tmux" "inside tmux session" \
                   || chk WARN "tmux" "NOT in tmux — an SSH drop will kill your run"

# Another tenant on the box invalidates the comparison entirely.
# mextd + mext-ai-engine each spin a core at ~100% by design, so a MEXT-on box
# idles at loadavg ~2.0. Comparing against a flat 2.0 flagged a healthy box as
# busy. Budget for MEXT's own threads, then look for anything ELSE.
MEXT_LOAD=0
[ "$MEXTD_ACTIVE" = "yes" ] && MEXT_LOAD=2
LOAD=$(awk '{print $1}' /proc/loadavg)
OTHER=$(ps -eo pcpu,comm --sort=-pcpu 2>/dev/null \
        | awk 'NR>1 && $1>20 && $2!~/^(mextd|mext-ai-engine)$/ {n++} END{print n+0}')
if awk -v l="$LOAD" -v b="$MEXT_LOAD" 'BEGIN{exit !(l < b + 1.5)}' && [ "$OTHER" -eq 0 ]; then
    chk PASS "idle box" "loadavg ${LOAD} (MEXT engine accounts for ~${MEXT_LOAD}); no other busy process"
else
    chk WARN "idle box" "loadavg ${LOAD} with ${OTHER} other busy process(es) - results will be noisy"
fi

# ------------------------------------------------------------- arm match ----
if [ -n "$ARM" ]; then
    echo; echo "Arm assertion: ${ARM}"
    if ( set -e; guard_arm "$ARM" ) >/dev/null 2>&1; then
        chk PASS "arm '${ARM}'" "box genuinely in this mode"
    else
        chk FAIL "arm '${ARM}'" "$( ( set -e; guard_arm "$ARM" ) 2>&1 | tr '\n' ' ' | head -c 200)"
    fi
fi

# ---------------------------------------------------------------- summary ----
{
  echo "{"
  printf '  "host": "%s", "utc": "%s", "arm": "%s",\n' "$(hostname)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ARM"
  printf '  "fail": %d, "warn": %d, "skip": %d,\n' "$NFAIL" "$NWARN" "$NSKIP"
  echo '  "checks": ['
  printf '    %s' "${ROWS[0]}"
  for r in "${ROWS[@]:1}"; do printf ',\n    %s' "$r"; done
  echo ""
  echo "  ]"
  echo "}"
} > "$JSON"

echo
echo "=================================================================="
printf ' FAIL=%d  WARN=%d  SKIP=%d\n' "$NFAIL" "$NWARN" "$NSKIP"
echo " Saved: ${JSON}"
echo "=================================================================="
if [ "$NFAIL" -gt 0 ]; then
    c_red "Do NOT run an arm until every FAIL is resolved — results would not be comparable."
    exit 1
fi
c_grn "Preflight OK. Safe to run the arm."
