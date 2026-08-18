#!/usr/bin/env bash
#
# test_cdr_model.sh — validate the CDR / penalty model against our OWN measured runs.
#
# The whole qualification method rests on one equation:
#     penalty = 1 + f x (1 - TC) x L / N_threads      (valid while CDR < ~0.5)
# If that does not reproduce the results we already have, an FAE must not carry
# it to a customer. This is the regression test for the model itself.
#
# The strong claim being tested: with TC = 0 — i.e. assuming MEXT's predictor
# contributes NOTHING — the model reproduces the measured compute_mem result to
# better than 1%. That is simultaneously (a) evidence the model works and
# (b) evidence the 91% headline is not a demonstration of the predictor.
#
# Runs anywhere. No MEXT, no root, no lab box.

set -uo pipefail
PASS=0; FAIL=0
ok(){  printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad(){ printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }

# penalty <fault_rate> <latency_us> <threads> <TC>
penalty() {
    awk -v f="$1" -v l="$2" -v n="$3" -v tc="$4" \
        'BEGIN{printf "%.4f", 1 + f*(1-tc)*l/1e6/n}'
}
close_to() {   # close_to <a> <b> <tolerance_pct> -> 0 if within
    awk -v a="$1" -v b="$2" -v t="$3" 'BEGIN{exit !(( (a>b?a-b:b-a) / b * 100) <= t)}'
}

echo "CDR / penalty model vs measured data"
echo

# ---- compute_mem, the headline run ----------------------------------------
# 19,996,449 cold accesses in 405.06 s baseline; 64 threads; L=128us measured.
F=$(awk 'BEGIN{printf "%.0f", 19996449/405.06}')
P=$(penalty "$F" 128 64 0)
PRED=$(awk -v b=405.06 -v p="$P" 'BEGIN{printf "%.1f", b*p}')
echo "  compute_mem: f=${F}/s, TC=0 (null predictor) -> penalty ${P}x -> ${PRED}s"
if close_to "$PRED" 445.33 1.0; then
    ok "null-predictor model reproduces the measured 445.33 s within 1%"
else
    bad "null-predictor model gives ${PRED}s vs measured 445.33 s"
fi

# The same model must NOT also fit if we assume a good predictor — otherwise it
# is unfalsifiable and would "confirm" anything.
P90=$(penalty "$F" 128 64 0.9)
PRED90=$(awk -v b=405.06 -v p="$P90" 'BEGIN{printf "%.1f", b*p}')
if close_to "$PRED90" 445.33 1.0; then
    bad "model also fits TC=0.9 (${PRED90}s) — it is unfalsifiable"
else
    ok "model does NOT fit TC=0.9 (${PRED90}s) — it discriminates"
fi

# ---- CDR gate boundaries ---------------------------------------------------
echo
echo "CDR gate"
cdr() { awk -v f="$1" -v b="$2" 'BEGIN{printf "%.4f", f*4096/1e9/b}'; }
C=$(cdr "$F" 6.0)
echo "  compute_mem CDR = ${C} (B=6 GB/s)"
awk -v c="$C" 'BEGIN{exit !(c < 0.1)}' \
  && ok "compute_mem falls in the PROCEED band (<0.1), consistent with its 1.10x" \
  || bad "compute_mem should be in the PROCEED band"

# seq_mem swept its cold region at ~476 GB/s in DRAM. Against a 6 GB/s device
# that is CDR ~79: catastrophically flash-bound. The model must say STOP.
CSEQ=$(awk 'BEGIN{printf "%.1f", 476.0/6.0}')
echo "  seq_mem     CDR = ${CSEQ}"
awk -v c="$CSEQ" 'BEGIN{exit !(c > 1.0)}' \
  && ok "seq_mem falls in the STOP band (>1.0)" \
  || bad "seq_mem should be in the STOP band"

# Independent cross-check: time to move the 424 GB cold region at 6 GB/s.
TSEQ=$(awk 'BEGIN{printf "%.0f", 424/6.0}')
echo "  seq_mem predicted flash-bound time = ${TSEQ}s vs 3.56s in DRAM (~$(awk -v t="$TSEQ" 'BEGIN{printf "%.0f", t/3.56}')x)"
[ "$TSEQ" -gt 60 ] && ok "predicts a large penalty for a bandwidth-bound sweep" \
                   || bad "should predict a large penalty"

# ---- monotonicity ----------------------------------------------------------
echo
echo "model sanity"
P0=$(penalty 50000 128 64 0.0)
P5=$(penalty 50000 128 64 0.5)
P9=$(penalty 50000 128 64 0.9)
awk -v a="$P0" -v b="$P5" -v c="$P9" 'BEGIN{exit !(a>b && b>c)}' \
  && ok "penalty decreases monotonically as TC rises (${P0} > ${P5} > ${P9})" \
  || bad "penalty must decrease as TC rises"

LO=$(penalty 1000 128 64 0);  HI=$(penalty 500000 128 64 0)
awk -v a="$LO" -v b="$HI" 'BEGIN{exit !(b>a)}' \
  && ok "penalty increases with cold-fault rate (${LO} -> ${HI})" \
  || bad "penalty must increase with fault rate"

# More threads amortise the stalls.
T1=$(penalty 50000 128 1 0); T64=$(penalty 50000 128 64 0)
awk -v a="$T1" -v b="$T64" 'BEGIN{exit !(a>b)}' \
  && ok "penalty falls with more threads (${T1} at 1 thread -> ${T64} at 64)" \
  || bad "penalty should fall with more threads"

echo
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
