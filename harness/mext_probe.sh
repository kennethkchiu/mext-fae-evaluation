#!/usr/bin/env bash
#
# mext_probe.sh — sample what MEXT is ACTUALLY doing while a workload runs.
#
# WHY THIS IS THE MOST IMPORTANT SCRIPT IN THE HARNESS.
#
# Everything before this measured wall-clock on synthetics we wrote. Wall-clock
# cannot distinguish "MEXT's predictor worked" from "the cold pages happened to
# still be in DRAM". Worked example from our own headline result:
#
#   compute_mem, 520 GB region, 384 GB DRAM, 20.0M accesses to the cold region.
#   Baseline 405.24 s, MEXT 445.33 s -> delta 40.09 s.
#   40.09 s / 20.0M cold accesses = 2.0 us per cold access.
#   An NVMe Gen4 random read is ~80-100 us.
#   So EITHER MEXT predicted ~94% of them, OR they were never on flash at all
#   (384 GB DRAM - 96 GB hot = 288 GB of slack, enough to hold 68% of the cold
#   region with no prediction whatsoever).
#
#   Wall-clock alone cannot tell those apart. `aimlstat` can.
#
# MEXT instruments its own predictor and we never read it. This samples:
#   counter_ai_training_correct_predictions / _total_predictions  -> accuracy
#   counter_sibyl_train_accurate_on_time / _late / _in_flight / _inaccurate
#        -> was the page there IN TIME? (late = predicted but too slow = still a stall)
#   counter_predictions_sent, _predictions_throttled
#   counter_pagemap_cache_hit / _miss
#   plus swap residency (how much is really on flash) and NVMe read counts.
#
# Usage:
#   ./mext_probe.sh start <tag>     # begin sampling in the background
#   ./mext_probe.sh stop            # stop and write the summary
#   ./mext_probe.sh snapshot <tag>  # one-shot capture
#   ./mext_probe.sh delta <before> <after>   # diff two snapshots
#
# Typical use — wrap a run:
#   ./mext_probe.sh start compute-mext5050
#   ./07_run_compute.sh mext5050 3
#   ./mext_probe.sh stop
#
# Emits <tag>_aimlstat.csv (time series) and <tag>_probe_summary.txt.

set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

AIML="${AIML:-/opt/mext/bin/aimlstat}"
INTERVAL="${PROBE_INTERVAL:-10}"
PIDFILE="${OUTDIR}/.mext_probe.pid"
TAGFILE="${OUTDIR}/.mext_probe.tag"

# Counters worth recording. Ordered so the derived ratios read left to right.
KEYS=(
  counter_ai_training_correct_predictions
  counter_ai_training_total_predictions
  counter_sibyl_train_accurate_on_time
  counter_sibyl_train_accurate_late
  counter_sibyl_train_accurate_in_flight
  counter_sibyl_train_inaccurate
  counter_sibyl_train_no_prediction
  counter_predictions_sent
  counter_predictions_throttled
  counter_pagemap_cache_hit
  counter_pagemap_cache_miss
  counter_pages_within_delta_bound
  counter_pages_outside_delta_bound
  counter_events_received
)

# aimlstat REQUIRES ROOT. Without it, it prints "Error: Permission denied" and
# every counter silently reads as 0 — which looks exactly like "the predictor did
# nothing". Use sudo -n and say so loudly if it is unavailable, rather than
# reporting a confident zero.
AIML_SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    if sudo -n true 2>/dev/null; then AIML_SUDO="sudo -n"; else AIML_NOROOT=1; fi
fi

read_counters() {   # -> "key=value" lines, empty if MEXT is off / no root
    [ -x "$AIML" ] || return 0
    ( cd "$(dirname "$AIML")" && $AIML_SUDO ./"$(basename "$AIML")" -a 2>/dev/null ) \
        | tr -d ' ' | grep -E '^[a-z_]+:' | sed 's/:/=/'
}

get() {             # get <blob> <key>
    printf '%s\n' "$1" | grep -m1 "^$2=" | cut -d= -f2 || true
}

flash_gb() {
    # MEXT exposes its backing store as a swap device (/dev/mextb). USED is the
    # flash-resident volume. Sizes come back like "163.1G"; strip the suffix.
    # Always emit a number so the CSV never gains an empty field.
    local v
    v=$(swapon --show=NAME,USED --noheadings 2>/dev/null \
        | awk '$1 ~ /mext/ {gsub(/[^0-9.]/,"",$2); print $2+0; exit}')
    printf '%s' "${v:-0}"
}

nvme_reads() {
    awk '$3 ~ /^nvme[0-9]+n1$/ {r+=$4} END {print r+0}' /proc/diskstats 2>/dev/null || echo 0
}

snapshot() {        # snapshot <tag>  -> writes a .snap file, echoes its path
    local tag="$1" stamp; stamp="$(date +%Y%m%d_%H%M%S)"
    local f="${OUTDIR}/${tag}_${stamp}.snap"
    mkdir -p "$OUTDIR"
    {
        echo "# mext_probe snapshot tag=${tag} utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "epoch=$(date +%s)"
        # `systemctl is-active` prints "inactive" AND exits non-zero, so a naive
        # `|| echo unknown` emits a spurious second line into the snapshot.
        echo "mextd_active=$(systemctl is-active mextd 2>/dev/null; true)"
        echo "flash_used_gb=$(flash_gb)"
        echo "nvme_reads=$(nvme_reads)"
        read_counters
    } > "$f"
    echo "$f"
}

summarise() {       # summarise <before.snap> <after.snap>
    local b a bb aa
    b="$1"; a="$2"
    bb="$(cat "$b")"; aa="$(cat "$a")"

    local d_corr d_tot d_ontime d_late d_inflight d_inacc d_nopred d_sent d_thr
    d_corr=$(( $(get "$aa" counter_ai_training_correct_predictions || echo 0) - $(get "$bb" counter_ai_training_correct_predictions || echo 0) ))
    d_tot=$((  $(get "$aa" counter_ai_training_total_predictions   || echo 0) - $(get "$bb" counter_ai_training_total_predictions   || echo 0) ))
    d_ontime=$(( $(get "$aa" counter_sibyl_train_accurate_on_time  || echo 0) - $(get "$bb" counter_sibyl_train_accurate_on_time  || echo 0) ))
    d_late=$((   $(get "$aa" counter_sibyl_train_accurate_late     || echo 0) - $(get "$bb" counter_sibyl_train_accurate_late     || echo 0) ))
    d_inflight=$(( $(get "$aa" counter_sibyl_train_accurate_in_flight || echo 0) - $(get "$bb" counter_sibyl_train_accurate_in_flight || echo 0) ))
    d_inacc=$((  $(get "$aa" counter_sibyl_train_inaccurate        || echo 0) - $(get "$bb" counter_sibyl_train_inaccurate        || echo 0) ))
    d_nopred=$(( $(get "$aa" counter_sibyl_train_no_prediction     || echo 0) - $(get "$bb" counter_sibyl_train_no_prediction     || echo 0) ))
    d_sent=$((   $(get "$aa" counter_predictions_sent              || echo 0) - $(get "$bb" counter_predictions_sent              || echo 0) ))
    d_thr=$((    $(get "$aa" counter_predictions_throttled         || echo 0) - $(get "$bb" counter_predictions_throttled         || echo 0) ))

    local fb fa rb ra
    fb=$(get "$bb" flash_used_gb); fa=$(get "$aa" flash_used_gb)
    rb=$(get "$bb" nvme_reads);    ra=$(get "$aa" nvme_reads)

    # Denominator for "did the app get its page in time": every fault the
    # predictor had an opinion about, plus the ones it missed entirely.
    local outcomes=$(( d_ontime + d_late + d_inflight + d_inacc + d_nopred ))

    # v1.1.0 on this box runs the "Transcend" predictor (aiengine-config.json
    # "predictors": ["Transcend"]), and the sibyl_* counters belong to a
    # DIFFERENT predictor — they stay at 0 no matter what the engine does.
    # Falling back to the Transcend/offset counters avoids reporting a confident
    # TC of 0 when the real signal lives elsewhere.
    local d_found d_notfound d_sent2 d_notswap
    d_found=$((    $(get "$aa" counter_page_prediction_offset_found     || echo 0) - $(get "$bb" counter_page_prediction_offset_found     || echo 0) ))
    d_notfound=$(( $(get "$aa" counter_page_prediction_offset_not_found || echo 0) - $(get "$bb" counter_page_prediction_offset_not_found || echo 0) ))
    d_notswap=$((  $(get "$aa" counter_pagemap_skipped_not_swapped      || echo 0) - $(get "$bb" counter_pagemap_skipped_not_swapped      || echo 0) ))
    local hitrate="n/a"
    if [ $(( d_found + d_notfound )) -gt 0 ]; then
        hitrate=$(awk -v f="$d_found" -v n="$d_notfound" 'BEGIN{printf "%.1f%%", f/(f+n)*100}')
    fi

    cat <<EOF
================================================================
 MEXT PREDICTOR BEHAVIOUR  (delta over the measured window)
================================================================
 Training accuracy
   correct / total          : ${d_corr} / ${d_tot}$( [ "${d_tot:-0}" -gt 0 ] && awk -v c="$d_corr" -v t="$d_tot" 'BEGIN{printf "   = %.1f%%", c/t*100}' )

 Outcome at the moment the page was needed
   accurate, ON TIME        : ${d_ontime}$( [ "$outcomes" -gt 0 ] && awk -v x="$d_ontime" -v n="$outcomes" 'BEGIN{printf "   (%.1f%%)", x/n*100}' )
   accurate but LATE        : ${d_late}$( [ "$outcomes" -gt 0 ] && awk -v x="$d_late" -v n="$outcomes" 'BEGIN{printf "   (%.1f%%)", x/n*100}' )
   in flight when needed    : ${d_inflight}
   INACCURATE               : ${d_inacc}$( [ "$outcomes" -gt 0 ] && awk -v x="$d_inacc" -v n="$outcomes" 'BEGIN{printf "   (%.1f%%)", x/n*100}' )
   no prediction at all     : ${d_nopred}$( [ "$outcomes" -gt 0 ] && awk -v x="$d_nopred" -v n="$outcomes" 'BEGIN{printf "   (%.1f%%)", x/n*100}' )
   ----------------------------------------------------------
   USEFUL PREFETCH RATE     : $( [ "$outcomes" -gt 0 ] && awk -v x="$d_ontime" -v n="$outcomes" 'BEGIN{printf "%.1f%%", x/n*100}' || echo "n/a" )
     (on-time only. LATE still stalls the application, so it does NOT count.)

 Prediction pipeline
   predictions sent         : ${d_sent}
   throttled                : ${d_thr}

 Transcend predictor (the one actually enabled in v1.1.0 on this box)
   prediction offset FOUND  : ${d_found}
   offset NOT found         : ${d_notfound}
   offset hit rate          : ${hitrate}
   skipped, page not swapped: ${d_notswap}
     (a large not-swapped count means most candidate pages were still in DRAM,
      so the predictor had little to do -- read this beside the flash residency)

 Flash / IO
   MEXT flash residency     : ${fb:-?} GB -> ${fa:-?} GB
   NVMe read ops            : $(( ${ra:-0} - ${rb:-0} ))

 HOW TO READ THIS
   $( [ "${AIML_NOROOT:-0}" = "1" ] && echo "!! NO ROOT: aimlstat needs sudo. Every counter above reads 0 because the
   !! tool was denied, NOT because the predictor did nothing. Re-run with sudo." )
   If the sibyl_* outcome counters are all zero, this build is not using that
   predictor -- v1.1.0 here runs "Transcend" (see /etc/opt/mext/aiengine-config.json).
   In that case use the Transcend block: offset hit rate is the prediction signal,
   and predictions_sent shows the engine is engaging at all.

   Judge any prediction number against TWO things or it is meaningless:
     1. the flash residency / not-swapped count -- a high hit rate on a workload
        whose pages never left DRAM proves nothing (this is the compute_mem trap);
     2. the access pattern -- a high hit rate on a stride-1 stream is nearly free
        and does not generalise to a customer's pointer-chasing application.
================================================================
EOF
}

case "${1:-}" in
  snapshot)
    f="$(snapshot "${2:-snap}")"; echo "$f"; cat "$f" ;;

  start)
    TAG="${2:?usage: $0 start <tag>}"
    mkdir -p "$OUTDIR"
    [ -x "$AIML" ] || warn "${AIML} not found - counters will be empty (MEXT off?)"
    START_SNAP="$(snapshot "${TAG}_before")"
    echo "$TAG" > "$TAGFILE"; echo "$START_SNAP" >> "$TAGFILE"
    CSV="${OUTDIR}/${TAG}_aimlstat.csv"
    { printf 'epoch,flash_gb,nvme_reads'; for k in "${KEYS[@]}"; do printf ',%s' "$k"; done; echo; } > "$CSV"
    (
      while :; do
        blob="$(read_counters)"
        printf '%s,%s,%s' "$(date +%s)" "$(flash_gb)" "$(nvme_reads)" >> "$CSV"
        for k in "${KEYS[@]}"; do printf ',%s' "$(get "$blob" "$k" || echo 0)" >> "$CSV"; done
        echo >> "$CSV"
        sleep "$INTERVAL"
      done
    ) & echo $! > "$PIDFILE"
    c_grn "[probe] sampling every ${INTERVAL}s -> ${CSV}  (pid $(cat "$PIDFILE"))"
    ;;

  stop)
    [ -f "$PIDFILE" ] || die "no probe running (no ${PIDFILE})"
    kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -f "$PIDFILE"
    TAG="$(head -1 "$TAGFILE")"; START_SNAP="$(tail -1 "$TAGFILE")"
    END_SNAP="$(snapshot "${TAG}_after")"
    OUT="${OUTDIR}/${TAG}_probe_summary.txt"
    summarise "$START_SNAP" "$END_SNAP" | tee "$OUT"
    echo; echo "Saved: ${OUT}"
    echo "Series: ${OUTDIR}/${TAG}_aimlstat.csv"
    ;;

  delta)
    summarise "${2:?before.snap}" "${3:?after.snap}" ;;

  *)
    sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
