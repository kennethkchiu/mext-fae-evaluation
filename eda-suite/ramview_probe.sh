#!/usr/bin/env bash
#
# ramview_probe.sh — run each EDA workload and capture MEXT RAM View's page
# temperature profile WHILE it runs.
#
# WHY THIS IS WORTH DOING
#   Every verdict in this suite so far was inferred from RUNTIME: we measured
#   how long a workload took with and without MEXT, then reasoned backwards
#   about whether it had a cold region. RAM View measures the thing directly.
#   Its Idle Page Tracking scanner samples real page temperature and reports
#   memory bucketed by time-since-last-access.
#
#   That turns "we think DRC has no cold tier" into a measurement, and it is
#   also how we check the workloads model what their headers claim. If
#   primesim_mem really does leave waveform history idle, RAM View should show
#   a large >=5 min bucket. If calibre_mem really does sweep everything, almost
#   nothing should ever get cold.
#
# HOW IT WORKS
#   mextviewd is an OpenTelemetry exporter, not a UI — it pushes to a gRPC
#   collector and does nothing if none is listening. otel_sink.py is a
#   dependency-free receiver that writes each scrape to JSONL. This script
#   starts the sink, points mextviewd at it, runs each workload, and tags the
#   scrape timeline with start/stop markers so samples can be attributed to a
#   workload afterwards.
#
# IMPORTANT — read before trusting the output
#   * IPT only tracks ALLOCATED pages. Free memory reports as "Untrackable",
#     so on an idle 755 GB box ~753 GB reads Untrackable and that is correct,
#     not a bug. Use a footprint that fills a large fraction of RAM.
#   * The scanner samples ~0.13% of pages. Buckets are estimates with sampling
#     error, not exact page counts.
#   * mextviewd polls every 5 s by default, so a workload must run for at least
#     a minute or two to produce a usable number of samples.
#
# Usage:  ./ramview_probe.sh [footprint_GB] [workload ...]
#         ./ramview_probe.sh 410 primesim_mem calibre_mem
#
# Leaves: /tmp/ramview.jsonl (scrapes) and results/ramview_marks_<stamp>.csv
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${HERE}/src"
OUT="${HERE}/results"
mkdir -p "$OUT"

GB="${1:-410}"; shift || true
WORKLOADS="${*:-primesim_mem redhawk_mem calibre_mem vcs_mem atpg_mem synth_mem}"

# Args are the calibrated ~90 s configurations from run_suite.sh.
declare -A A
A[redhawk_mem]="1000 2900 64 12"
A[formality_mem]="100 3 64 40000"
A[primesim_mem]="40 20000 64 0.15 8"
A[synth_mem]="2000 175 64 400"
A[atpg_mem]="2000 1100 64 40"
A[vcs_mem]="10000 16000 64 96"
A[calibre_mem]="15000 100 64 6"
A[sta_mem]="20 3000 64 0.20"

STAMP="$(date +%Y%m%d_%H%M%S)"
MARKS="${OUT}/ramview_marks_${STAMP}.csv"
echo "workload,phase,epoch" > "$MARKS"

# --- sink -------------------------------------------------------------------
if ! ss -lnt 2>/dev/null | grep -q 127.0.0.1:4317; then
    echo "starting OTLP sink..."
    nohup python3 "${HERE}/otel_sink.py" --out /tmp/ramview.jsonl --quiet \
        > /tmp/otel_sink.log 2>&1 &
    sleep 3
fi
ss -lnt 2>/dev/null | grep -q 127.0.0.1:4317 \
    || { echo "FATAL: sink not listening on 4317"; exit 1; }

# --- mextviewd --------------------------------------------------------------
# Needs otel_collector_host set to the sink, or it exports nowhere.
if ! systemctl is-active --quiet mextviewd; then
    echo "mextviewd is not running. Start it with:"
    echo "  sudo sed -i 's|^otel_collector_host:.*|otel_collector_host: \"127.0.0.1\"|' /etc/opt/mext/mextview-config.yaml"
    echo "  sudo systemctl start mextviewd"
    exit 1
fi

echo "sampling with mextviewd (5 s poll). Footprint ${GB} GB."
echo "workloads: ${WORKLOADS}"
echo

for W in $WORKLOADS; do
    BIN="${SRC}/${W}"
    [ -x "$BIN" ] || { echo "skip ${W} (no binary)"; continue; }
    echo "=== ${W} ==="
    # A few idle scrapes first, so each workload has its own quiet baseline
    # rather than inheriting the tail of the previous one.
    sleep 12
    echo "${W},start,$(date +%s)" >> "$MARKS"
    # shellcheck disable=SC2086
    "$BIN" "$GB" ${A[$W]} > "/tmp/ramview_${W}.log" 2>&1 || echo "  (workload exited non-zero)"
    echo "${W},stop,$(date +%s)" >> "$MARKS"
    T=$(grep -o 'time_s=[0-9.]*' "/tmp/ramview_${W}.log" | cut -d= -f2 || true)
    echo "  ${W}: ${T:-?} s"
done

echo
echo "marks:   ${MARKS}"
echo "scrapes: /tmp/ramview.jsonl"
echo "analyse: python3 ${HERE}/ramview_analyze.py /tmp/ramview.jsonl ${MARKS}"
