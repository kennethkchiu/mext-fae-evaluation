#!/usr/bin/env bash
#
# test_report.sh — smoke-test 03_compare.sh and 09_report.sh against synthetic
# result files that reproduce the real evaluation's numbers.
#
# Guards the two failure modes that would put a wrong number on a slide:
#   1. 03_compare.sh averaging a throughput column under a "peak memory" heading.
#   2. 09_report.sh silently omitting a missing control instead of flagging it.
#
# Usage:  ./tests/test_report.sh

set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
H="${HERE}/.."
R="$(mktemp -d)"
trap 'rm -rf "$R"' EXIT
PASS=0; FAIL=0

ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }
has() { grep -q -- "$2" <<<"$1" && ok "$3" || bad "$3"; }
hasnt() { grep -q -- "$2" <<<"$1" && bad "$3" || ok "$3"; }

# --- fixtures: the real numbers from the Aug-2026 evaluation ----------------
cat > "$R/compute_baseline_a.csv" <<'EOF'
run,kept,time_s,accesses_per_s,est_GFLOPS,cold_hits
1,no,404.94,4939010,39.5,19996449
2,yes,405.04,4937733,39.5,19996449
3,yes,405.08,4937265,39.5,19996449
EOF
cat > "$R/compute_mext5050_a.csv" <<'EOF'
run,kept,time_s,accesses_per_s,est_GFLOPS,cold_hits
1,no,454.00,4405255,35.2,19996449
2,yes,446.43,4479996,35.8,19996449
3,yes,444.22,4502279,36.0,19996449
EOF
cat > "$R/seq_baseline_a.csv" <<'EOF'
run,kept,time_s,cold_sweep_GBps
1,no,3.60,470.1
2,yes,3.56,476.0
EOF
cat > "$R/zipf_mext5050_a.csv" <<'EOF'
run,kept,time_s,accesses_per_s
1,no,493.16,3041603
2,yes,476.52,3147841
3,yes,478.54,3134562
EOF
cat > "$R/junk_a.csv" <<'EOF'
run,kept,mystery,other
2,yes,1,2
EOF
echo "### proof" > "$R/compute_baseline_proof_a.txt"

# --- 03_compare.sh ----------------------------------------------------------
echo "03_compare.sh"
OUT="$(bash "$H/03_compare.sh" "$R" 2>&1)"

has "$OUT" "GFLOPS"          "labels compute rows with the GFLOPS unit"
has "$OUT" "GB/s"            "labels seq rows with the GB/s unit"
has "$OUT" "acc/s"           "labels zipf rows with the acc/s unit"
hasnt "$OUT" "avg_peak_GB"   "no longer prints a fixed peak_GB heading for all schemas"
has "$OUT" "unknown schema"  "flags an unrecognized schema instead of averaging it"
# 476.0 GB/s must NOT be presented as a memory footprint
if grep -qE '^seq_baseline_a .*476\.00 +GB/s' <<<"$OUT"; then
    ok "seq throughput reported as GB/s, not peak memory"
else
    bad "seq throughput reported as GB/s, not peak memory"; echo "$OUT" | grep seq_
fi
# averages must be right: (405.04+405.08)/2 = 405.06
grep -qE 'compute_baseline_a +2 +405\.06' <<<"$OUT" \
    && ok "computes the documented 405.06 s baseline mean" \
    || { bad "computes the documented 405.06 s baseline mean"; grep compute_baseline <<<"$OUT"; }
grep -q 'n=1: unreplicated' <<<"$OUT" \
    && ok "warns when only one kept run was averaged" \
    || bad "warns when only one kept run was averaged"

# --- 09_report.sh -----------------------------------------------------------
echo
echo "09_report.sh"
REP="$(OUTDIR="$R" bash "$H/09_report.sh" "$R" 2>&1)"

grep -qE '405\.0[0-9]' <<<"$REP" && ok "reports the compute baseline mean"  || bad "reports the compute baseline mean"
grep -qE '44[0-9]\.[0-9]' <<<"$REP" && ok "reports the MEXT 50/50 mean"     || bad "reports the MEXT 50/50 mean"
grep -q '91% of baseline' <<<"$REP" && ok "derives 91% of baseline"         || { bad "derives 91% of baseline"; grep -i compute_mem <<<"$REP"; }
grep -q 'PARITY' <<<"$REP"          && ok "classifies 91% as PARITY"        || bad "classifies 91% as PARITY"
grep -q 'MISSING' <<<"$REP"         && ok "flags the missing OOM control"   || bad "flags the missing OOM control"
grep -qi 'synthetic proxy' <<<"$REP" && ok "carries the synthetic-proxy caveat" || bad "carries the synthetic-proxy caveat"
# zipf has a mext arm but no baseline -> must be surfaced, not dropped
grep -q 'incomplete pair' <<<"$REP" && ok "flags an incomplete arm pair"    || bad "flags an incomplete arm pair"

echo
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || { echo; echo "--- report output ---"; echo "$REP"; exit 1; }
