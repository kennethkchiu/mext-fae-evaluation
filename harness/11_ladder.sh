#!/usr/bin/env bash
#
# 11_ladder.sh — L1/L3: the predictability ladder. THE experiment this
# evaluation never ran.
#
# Every MEXT measurement we own used uniformly-random cold access (verified in
# source: compute_mem.c:90, zipf_mem.c:98). MEXT predicts SEQUENCES; a uniform
# random stream has none. So we have never observed the mechanism working or
# failing — we ran the worst case three times and drew conclusions from it.
#
# This walks the SAME workload up a ladder of cold-access predictability, holding
# footprint, page count, access count and compute byte-for-byte constant. Only the
# ORDER changes. If Timely Coverage moves across rungs, that difference IS the
# predictor — nothing else varied.
#
#   seq        stride-1. Trivially predictable. Upper bound on TC.
#   stride:16  fixed stride. Zero entropy; probes prefetch REACH.
#   loop       fixed permutation replayed every pass. High entropy on pass 1,
#              zero given history -> the honest "does it LEARN?" test.
#   chase      same permutation, strictly serialised (one outstanding miss).
#              Models pointer-chasing / netlist traversal.
#   rand       fresh permutation each pass. Unlearnable. Lower bound —
#              and what all our prior measurements actually did.
#
# TWO ACCEPTANCE GATES (from L1). Both must hold or every TC number downstream
# is uninterpretable:
#   seq  -> TC >= 0.90    (a predictor that cannot follow stride-1 is not working)
#   rand -> TC <= 0.05    (TC > 0.30 on uniform random is definitionally
#                          impossible and means the counters do not mean what
#                          their names say)
#
# FLOPS=0 throughout: compute time dilutes the signal. That is the FLOPs-dial
# lesson — 91% at 4000 FLOPs is ~20% at 100 FLOPs with identical memory behaviour.
#
# Usage:
#   ./11_ladder.sh <baseline|mext5050> [orders...]
#   default orders: seq stride:16 loop chase rand
#
# Env: L_GB (region, default 300)  L_HOT_GB (32)  L_COLD_GB (256)
#      L_ACC_M (accesses in millions, default 40)  L_THREADS (64)

set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [orders...]}"; shift || true
ORDERS=("$@"); [ "${#ORDERS[@]}" -gt 0 ] || ORDERS=(seq stride:16 loop chase rand)

L_GB="${L_GB:-300}"; L_HOT_GB="${L_HOT_GB:-32}"; L_COLD_GB="${L_COLD_GB:-256}"
L_ACC_M="${L_ACC_M:-40}"; L_THREADS="${L_THREADS:-64}"
BIN="${HERE}/cold_order"
mkdir -p "$OUTDIR"

require_tmux "$@"
build_if_stale "$BIN" "${HERE}/cold_order.c" -lm
detect_mode
print_mode
guard_arm "$ARM"

STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUTDIR}/ladder_${ARM}_${STAMP}.csv"
PROOF="$(capture_proof "ladder" "$ARM" "$STAMP")"
write_manifest "${OUTDIR}/ladder_${ARM}_manifest_${STAMP}.json" \
    "workload=cold_order-ladder" "arm=${ARM}" "orders=${ORDERS[*]}" \
    "region_gb=${L_GB}" "hot_gb=${L_HOT_GB}" "cold_set_gb=${L_COLD_GB}" \
    "accesses_m=${L_ACC_M}" "flops=0" "threads=${L_THREADS}"

echo "order,time_s,cold_hits,cold_fault_rate,cold_demand_gbps,tc,offset_hit_rate,pred_sent,offset_found,offset_notfound,flash_gb" > "$RESULT"

AIML="/opt/mext/bin/aimlstat"
# aimlstat needs ROOT; without it every counter silently reads 0, which is
# indistinguishable from "the predictor did nothing". Fail loudly instead.
AIML_SUDO=""; [ "$(id -u)" -ne 0 ] && { sudo -n true 2>/dev/null && AIML_SUDO="sudo -n" || warn "aimlstat needs root - prediction counters will be EMPTY, not zero"; }
read_ctr() { [ -x "$AIML" ] && ( cd "$(dirname "$AIML")" && $AIML_SUDO ./aimlstat -a 2>/dev/null ) | tr -d ' ' | sed 's/:/=/' || true; }
val() { printf '%s\n' "$1" | grep -m1 "^$2=" | cut -d= -f2 || echo 0; }

echo
echo "=================================================================="
echo " PREDICTABILITY LADDER — arm=${ARM}"
echo "   region ${L_GB}GB | hot ${L_HOT_GB}GB | cold set ${L_COLD_GB}GB"
echo "   ${L_ACC_M}M accesses | FLOPS=0 (memory-bound) | ${L_THREADS} threads"
echo "=================================================================="

for ord in "${ORDERS[@]}"; do
    echo
    echo "--- order: ${ord} ---"
    B4="$(read_ctr)"
    F4="$(swapon --show=NAME,USED --noheadings 2>/dev/null | awk '$1~/mext/{gsub(/[^0-9.]/,"",$2);print $2+0;exit}')"

    if ! OUT=$("$BIN" "$L_GB" "$L_HOT_GB" "$L_COLD_GB" 100 "$L_ACC_M" 0 "$ord" "$L_THREADS" 2>&1); then
        c_red "[FAIL] order ${ord}:"; echo "$OUT" | tail -3
        echo "${ord},FAILED,,,,,,,,,," >> "$RESULT"; continue
    fi
    echo "$OUT" | tail -1

    AF="$(read_ctr)"
    F5="$(swapon --show=NAME,USED --noheadings 2>/dev/null | awk '$1~/mext/{gsub(/[^0-9.]/,"",$2);print $2+0;exit}')"

    T=$(printf '%s' "$OUT"  | grep -o 'time_s=[0-9.]*'            | cut -d= -f2 || true)
    CH=$(printf '%s' "$OUT" | grep -o 'cold_hits=[0-9]*'          | cut -d= -f2 || true)
    FR=$(printf '%s' "$OUT" | grep -o 'cold_fault_rate=[0-9]*'    | cut -d= -f2 || true)
    DG=$(printf '%s' "$OUT" | grep -o 'cold_demand_GBps=[0-9.]*'  | cut -d= -f2 || true)

    # Timely Coverage: on_time / (all demand-fault outcomes).
    # accurate_late does NOT count — the page arrived after the thread stalled.
    d() { echo $(( $(val "$AF" "$1") - $(val "$B4" "$1") )); }
    FOUND=$(d counter_page_prediction_offset_found)
    NOTFOUND=$(d counter_page_prediction_offset_not_found)
    SENT=$(d counter_predictions_sent)
    ONT=$(d counter_sibyl_train_accurate_on_time)
    LATE=$(d counter_sibyl_train_accurate_late)
    INFL=$(d counter_sibyl_train_accurate_in_flight)
    INAC=$(d counter_sibyl_train_inaccurate)
    NOPR=$(d counter_sibyl_train_no_prediction)
    DEN=$(( ONT + LATE + INFL + INAC + NOPR ))
    TC="n/a"; PREC="n/a"
    if [ "$DEN" -gt 0 ]; then
        TC=$(awk -v a="$ONT" -v n="$DEN" 'BEGIN{printf "%.4f", a/n}')
        # precision = of predictions made, how many were right (any timing)
        MADE=$(( ONT + LATE + INFL + INAC ))
        [ "$MADE" -gt 0 ] && PREC=$(awk -v a="$ONT" -v l="$LATE" -v i="$INFL" -v m="$MADE" 'BEGIN{printf "%.4f", (a+l+i)/m}')
    fi

    # v1.1.0 on this box runs the "Transcend" predictor (see
    # /etc/opt/mext/aiengine-config.json), and the sibyl_* counters belong to a
    # different one — they stay at 0 regardless. Offset hit rate is the live
    # prediction signal here; TC is reported only if sibyl_* is actually populated.
    OHR="n/a"
    [ $(( FOUND + NOTFOUND )) -gt 0 ] && OHR=$(awk -v f="$FOUND" -v n="$NOTFOUND" 'BEGIN{printf "%.4f", f/(f+n)}')
    printf '  offset_hit_rate=%s  predictions_sent=%s  (found=%s notfound=%s)  TC=%s  flash %s->%s GB\n' \
        "$OHR" "$SENT" "$FOUND" "$NOTFOUND" "$TC" "${F4:-0}" "${F5:-0}"
    echo "${ord},${T},${CH},${FR},${DG},${TC},${OHR},${SENT},${FOUND},${NOTFOUND},${F5:-0}" >> "$RESULT"
done

append_index "ladder" "$ARM" "$RESULT" "${#ORDERS[@]} orders"

echo
echo "=================================================================="
echo " RESULT: ${RESULT}"
echo "=================================================================="
column -s, -t "$RESULT" 2>/dev/null || cat "$RESULT"

if [ "$ARM" = "mext5050" ]; then
cat <<'EOF'

ACCEPTANCE GATES (these validate the COUNTERS, before any conclusion):
  seq  must give TC >= 0.90 — a predictor that cannot follow stride-1 is broken
                              or the counters do not mean what they say.
  rand must give TC <= 0.05 — TC > 0.30 on uniform random is definitionally
                              impossible; if you see it, STOP: every TC number
                              in this campaign is void.

READING THE LADDER
  TC falling monotonically seq -> rand is the predictor working as designed.
  A flat, low TC across all rungs means the predictor never engaged: the value
  of MEXT on this box is fast flash plus capacity, NOT the AI. That is still a
  legitimate story, but it is a DIFFERENT story and must be told as such.
  The loop-vs-rand gap is the money number: identical page set, identical
  entropy per pass, differing only in whether history repeats. Any TC gap there
  is learning, and nothing else.
EOF
fi
