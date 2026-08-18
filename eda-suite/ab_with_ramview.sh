#!/usr/bin/env bash
#
# ab_with_ramview.sh — run the two-workload EDA A/B with MEXT RAM View sampling
# page temperature throughout.
#
# WHY BOTH PHASES
#   TIMING phase runs the standard calibrated configs, so the runtimes stay
#   directly comparable to the published A/B numbers (RESULTS_LOG 7.11).
#   PROFILE phase re-runs each workload long enough for pages to AGE past the
#   5-minute bucket. At ~90 s a page physically cannot reach ">=5 min", so a
#   short probe reports ~0% cold for every workload — including PrimeSim, which
#   is really 99.5% cold. Reporting only the short probe would invert the
#   conclusion. See RESULTS_LOG 7.13.
#
#   Run this on BOTH arms. The MEXT-arm profile is the interesting one: it shows
#   what the tiering engine actually does to the page distribution, which the
#   baseline arm cannot show.
#
# ALWAYS run under tmux.
#
# Usage:  ./ab_with_ramview.sh <baseline|mext5050> [runs]
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
HARNESS="$(cd "${HERE}/../mext-fae-harness" && pwd)"
# shellcheck source=../mext-fae-harness/_lib.sh
source "${HARNESS}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> [runs]}"
RUNS="${2:-3}"
GB="${GB:-410}"
SRC="${HERE}/src"
OUT="${HERE}/results"
mkdir -p "$OUT"

detect_mode
print_mode
guard_arm "$ARM"

STAMP="$(date +%Y%m%d_%H%M%S)"
CSV="${OUT}/ab_${ARM}_${STAMP}.csv"
MARKS="${OUT}/abrv_marks_${ARM}_${STAMP}.csv"
JSONL="/tmp/abrv_${ARM}.jsonl"
PROOF="$(capture_proof "abrv" "$ARM" "$STAMP")"
write_manifest "${OUT}/ab_${ARM}_manifest_${STAMP}.json" \
    "suite=ab_ramview" "arm=${ARM}" "runs=${RUNS}" "footprint_gb=${GB}"

echo "workload,run,kept,time_s,cold_demand_GBps" > "$CSV"
echo "workload,phase,epoch" > "$MARKS"

# --- RAM View plumbing ------------------------------------------------------
# mextviewd exports OTLP/gRPC and does nothing without a collector on :4317.
rm -f "$JSONL"
pkill -f otel_sink.py 2>/dev/null || true
sleep 1
nohup python3 "${HERE}/otel_sink.py" --out "$JSONL" --quiet > /tmp/sink_${ARM}.log 2>&1 &
sleep 3
ss -lnt 2>/dev/null | grep -q 127.0.0.1:4317 || { c_red "FATAL: sink not listening"; exit 1; }
# mextviewd needs root to start, and a sudo timestamp warmed in the parent
# shell does NOT survive into a detached tmux session on this box. So accept an
# already-running daemon (the normal case: start it before launching this) and
# only try to start it ourselves as a fallback.
if ! systemctl is-active --quiet mextviewd; then
    sudo -n systemctl restart mextviewd 2>/dev/null || true
    sleep 8
fi
systemctl is-active --quiet mextviewd || {
    c_red "FATAL: mextviewd is not running, so no page-temperature data will be"
    c_red "       collected. Start it BEFORE launching this script:"
    c_red "         sudo systemctl start mextviewd"
    exit 1; }
c_grn "RAM View sampling (5 s poll) -> ${JSONL}"

# The calibrated A/B configs — unchanged, so runtimes stay comparable.
declare -A A
A[primesim_mem]="40 20000 64 0.15 8"
A[sta_mem]="20 3000 64 0.20"
# Long-form configs for the temperature profile: ~10 min so pages can age.
declare -A L
L[primesim_mem]="40 150000 64 0.15 8"
L[sta_mem]="20 50000 64 0.20"

# ============================ PHASE 1: TIMING ==============================
for W in primesim_mem sta_mem; do
    BIN="${SRC}/${W}"
    build_if_stale "$BIN" "${SRC}/${W}.c" -lm
    echo ""; c_grn "=== TIMING ${W} (${GB} GB, ${A[$W]}) ==="
    for i in $(seq 1 "$RUNS"); do
        KEEP="yes"; [ "$i" -eq 1 ] && [ "$RUNS" -gt 1 ] && KEEP="no"
        printf '  run %d/%d (kept=%s) ... ' "$i" "$RUNS" "$KEEP"
        # shellcheck disable=SC2086
        if ! O=$("$BIN" "$GB" ${A[$W]} 2>/dev/null); then
            c_red "FAILED"; echo "${W},${i},FAILED,," >> "$CSV"; continue
        fi
        T=$(printf '%s' "$O" | grep -o 'time_s=[0-9.]*'           | cut -d= -f2 || true)
        C=$(printf '%s' "$O" | grep -o 'cold_demand_GBps=[0-9.]*' | cut -d= -f2 || true)
        [ -z "$T" ] && { c_red "UNPARSABLE"; echo "${W},${i},FAILED,," >> "$CSV"; continue; }
        echo "${T} s"
        echo "${W},${i},${KEEP},${T},${C:-}" >> "$CSV"
    done
done

# ======================= PHASE 2: TEMPERATURE PROFILE ======================
# Long runs, marked so scrapes can be attributed. These are NOT timing runs and
# their durations are deliberately not comparable to phase 1.
for W in primesim_mem sta_mem; do
    BIN="${SRC}/${W}"
    echo ""; c_grn "=== PROFILE ${W} (long run, for page aging) ==="
    sleep 15                       # quiet gap so each profile has its own start
    echo "${W},start,$(date +%s)" >> "$MARKS"
    # shellcheck disable=SC2086
    "$BIN" "$GB" ${L[$W]} > "/tmp/prof_${ARM}_${W}.log" 2>&1 || echo "  (exited non-zero)"
    echo "${W},stop,$(date +%s)" >> "$MARKS"
    echo "  elapsed: $(grep -o 'time_s=[0-9.]*' "/tmp/prof_${ARM}_${W}.log" | cut -d= -f2 || echo '?') s"
done

# --- capture MEXT's own counters while we still hold the arm ---------------
if [ "$ARM" = "mext5050" ]; then
    CTR="${OUT}/ab_${ARM}_predictor_${STAMP}.txt"
    if sudo -n true 2>/dev/null; then
        sudo -n /opt/mext/bin/aimlstat 2>/dev/null | tee "$CTR" | head -12
    else
        # A silent 0 here is how a wrong conclusion got published once already.
        echo "STATUS: UNAVAILABLE (no root) - these are NOT zeros" | tee "$CTR"
    fi
fi

sudo -n systemctl stop mextviewd 2>/dev/null || warn 'could not stop mextviewd (no root) - stop it manually'
sleep 2
pkill -f otel_sink.py 2>/dev/null || true

echo ""
c_grn "=== timing means (kept runs) ==="
awk -F, 'NR>1 && $3=="yes" && $4!="" {n[$1]++; s[$1]+=$4}
         END{for(w in n) printf "  %-14s %8.2f s (n=%d)\n", w, s[w]/n[w], n[w]}' "$CSV" | sort
echo ""
echo "csv:     ${CSV}"
echo "marks:   ${MARKS}"
echo "scrapes: ${JSONL}"
echo "proof:   ${PROOF}"
