#!/usr/bin/env bash
#
# 20_gate1_hotcold.sh — GATE 1: does this application have the SHAPE MEXT needs?
#
# ZERO INSTALL. No MEXT, no reboot, no kernel module. Runs against the customer's
# own unmodified binary while it does its normal work.
#
# THE QUESTION: MEXT offloads cold pages to flash and predicts them back. That
# only pays if there ARE cold pages and the hot set still fits in the reduced
# DRAM. GAPBS PageRank fails this gate — it sweeps its whole graph every
# iteration, so ~100% of pages are hot, there is nothing to tier, and MEXT was
# 2.89x slower purely from tiering overhead. Ten minutes here avoids that.
#
# METHOD: Linux idle page tracking. Clear the idle bitmap, let the app run for a
# window, then re-read: pages the kernel un-set are pages that were touched.
#   hot  = touched within the window
#   cold = present but untouched
#
# CAVEAT THE FAE MUST STATE OUT LOUD: this measures the fraction of PAGES that
# are hot. It says nothing about what fraction of ACCESSES go to them. Those are
# different numbers and conflating them is how the original study went wrong
# (18.5% of pages hot, but 99% of accesses hot). Gate 2 measures the access side.
#
# Usage:
#   ./20_gate1_hotcold.sh --pid <PID> [--window 300] [--target-dram-gb N]
#   ./20_gate1_hotcold.sh --cmd "./my_app args" [--window 300]
#
# Requires: root (for /sys/kernel/mm/page_idle/bitmap), CONFIG_IDLE_PAGE_TRACKING.
# Debian 12 and SLES 15 ship without IPT — MEXT's own installer preflights this.

set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../_lib.sh
source "${HERE}/_lib.sh"

PID=""; CMD=""; WINDOW=300; TARGET_DRAM=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pid) PID="$2"; shift 2 ;;
    --cmd) CMD="$2"; shift 2 ;;
    --window) WINDOW="$2"; shift 2 ;;
    --target-dram-gb) TARGET_DRAM="$2"; shift 2 ;;
    -h|--help) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

IPT=/sys/kernel/mm/page_idle/bitmap
[ -e "$IPT" ] || die "idle page tracking unavailable (${IPT} missing).
        Kernel needs CONFIG_IDLE_PAGE_TRACKING=y. Debian 12 / SLES 15 ship without it.
        Without IPT you cannot measure the hot/cold split — fall back to peak RSS
        vs target DRAM only, and say so on the report."
[ "$(id -u)" -eq 0 ] || die "must run as root (reads ${IPT} and /proc/<pid>/pagemap)"

if [ -z "$PID" ]; then
    [ -n "$CMD" ] || die "give --pid or --cmd"
    info "launching: ${CMD}"
    # shellcheck disable=SC2086
    $CMD & PID=$!
    sleep 20                     # let it allocate and reach steady state
fi
kill -0 "$PID" 2>/dev/null || die "pid ${PID} is not running"

COMM="$(cat /proc/"$PID"/comm 2>/dev/null || echo '?')"
mkdir -p "$OUTDIR"
STAMP="$(date +%Y%m%d_%H%M%S)"
OUT="${OUTDIR}/gate1_hotcold_${COMM}_${STAMP}.txt"

echo "=================================================================="
echo " GATE 1 — hot/cold shape   pid=${PID} (${COMM})   window=${WINDOW}s"
echo "=================================================================="

# ---- footprint -------------------------------------------------------------
rss_kb() { awk '/^Rss:/{s+=$2} END{print s+0}' /proc/"$1"/smaps_rollup 2>/dev/null \
             || awk '/^VmRSS:/{print $2}' /proc/"$1"/status 2>/dev/null; }
R0=$(rss_kb "$PID")
info "RSS now: $(awk -v k="$R0" 'BEGIN{printf "%.1f", k/1048576}') GB"

# ---- idle page tracking ----------------------------------------------------
# Set every present page idle, wait, then count how many the kernel cleared.
mark_idle_and_count() {   # -> "present hot" on stdout
    "$HERE"/qualify/_idle_scan.py "$1" "$2"
}

info "marking pages idle and observing for ${WINDOW}s (app keeps running)..."
RES="$("$HERE"/qualify/_idle_scan.py "$PID" "$WINDOW")" || die "idle scan failed"
PRESENT=$(echo "$RES" | awk '{print $1}')
HOT=$(echo "$RES" | awk '{print $2}')
[ "${PRESENT:-0}" -gt 0 ] || die "no resident pages sampled — did the process exit?"

COLD=$(( PRESENT - HOT ))
PRESENT_GB=$(awk -v p="$PRESENT" 'BEGIN{printf "%.1f", p*4096/1073741824}')
HOT_GB=$(awk -v p="$HOT" 'BEGIN{printf "%.1f", p*4096/1073741824}')
COLD_GB=$(awk -v p="$COLD" 'BEGIN{printf "%.1f", p*4096/1073741824}')
HOT_PCT=$(awk -v h="$HOT" -v p="$PRESENT" 'BEGIN{printf "%.1f", h/p*100}')

{
echo "### GATE 1 — hot/cold shape"
echo "utc=$(date -u +%Y-%m-%dT%H:%M:%SZ) host=$(hostname) pid=${PID} comm=${COMM} window_s=${WINDOW}"
echo "present_pages=${PRESENT} hot_pages=${HOT} cold_pages=${COLD}"
echo "footprint_gb=${PRESENT_GB} hot_gb=${HOT_GB} cold_gb=${COLD_GB} hot_pct_of_pages=${HOT_PCT}"
} > "$OUT"

cat <<EOF

  footprint (resident) : ${PRESENT_GB} GB
  HOT  (touched in ${WINDOW}s) : ${HOT_GB} GB   (${HOT_PCT}% of pages)
  COLD (present, untouched)   : ${COLD_GB} GB

EOF

# ---- verdict ---------------------------------------------------------------
VERDICT="PASS"; REASON=""
awk -v h="$HOT_PCT" 'BEGIN{exit !(h > 85)}' && { VERDICT="FAIL"; REASON="nearly all pages are hot — nothing to tier"; }
if [ -n "$TARGET_DRAM" ]; then
    # hot set must fit the reduced DRAM with headroom
    FITS=$(awk -v hg="$HOT_GB" -v t="$TARGET_DRAM" 'BEGIN{print (hg < t*0.8) ? 1 : 0}')
    [ "$FITS" = "1" ] || { VERDICT="FAIL"; REASON="hot set ${HOT_GB} GB does not fit ${TARGET_DRAM} GB with 20% headroom"; }
    echo "  target DRAM: ${TARGET_DRAM} GB — hot set $( [ "$FITS" = 1 ] && echo FITS || echo "DOES NOT FIT" )"
fi

echo "verdict=${VERDICT} reason=${REASON}" >> "$OUT"
echo
if [ "$VERDICT" = "PASS" ]; then
    c_grn "GATE 1: PASS — this workload has the shape MEXT needs."
    echo  "Next: ./qualify/21_gate2_cdr.sh --pid <PID> --target-dram-gb <N>"
else
    c_red "GATE 1: FAIL — ${REASON}"
    echo  "Do not proceed. MEXT tiers cold pages; without a cold tier you pay overhead"
    echo  "for nothing (our GAPBS run: 2.89x slower, ~100% hot)."
fi
echo
echo "IMPORTANT: this is the fraction of PAGES that are hot. It is NOT the fraction"
echo "of ACCESSES. Gate 2 measures the access side, which is what decides the penalty."
echo "Saved: ${OUT}"
[ "$VERDICT" = "PASS" ]
