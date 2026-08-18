#!/usr/bin/env bash
#
# 21_gate2_cdr.sh — GATE 2: Cold Demand Ratio. Predict MEXT's penalty BEFORE install.
#
# THIS IS THE MOST USEFUL SCRIPT IN THE HARNESS FOR AN FAE.
#
# It answers "will MEXT help my workload, and by how much?" using the customer's
# own unmodified binary, with MEXT NOT INSTALLED and no reboot. That matters for
# three reasons:
#   1. You can reach a NO before exposing a customer kernel to a driver that has
#      already required a BMC power cycle on our own lab box (v1.1.0 defect).
#   2. Every ratio-to-baseline metric needs an all-DRAM reference run — which the
#      customer cannot do, because not having enough DRAM is why they are talking
#      to you. CDR needs no reference run.
#   3. It produces a WRITTEN PREDICTION before install, which you then check
#      after. That is what separates engineering from a demo.
#
# THE MODEL
#   f    = cold-page faults per second under the reduced-DRAM budget
#   B    = measured NVMe read bandwidth (do NOT assume 6 GB/s — measure it)
#   CDR  = f * 4096 / B         ... demand for flash bytes vs what flash can supply
#   penalty = 1 + f * (1 - TC) * L / N_threads       (valid while CDR < ~0.5)
#     TC = timely coverage (0 before install; measured after, via mext_probe.sh)
#     L  = per-fault latency (~128 us measured on our box, NVMe through the daemon)
#
# Validated against our own data with TC=0 (a NULL predictor):
#   compute_mem: f=49,367/s -> CDR 0.034, penalty 1.099 -> predicted 445.1 s
#                measured 445.33 s. Error 0.06%.
# That is also the finding: our headline "91%" is fully explained WITHOUT the
# predictor contributing anything.
#
# HOW THE COLD-FAULT RATE IS MEASURED WITHOUT MEXT
#   cgroup v2 memory.high squeezes the process to the target DRAM budget and
#   forces reclaim. The resulting pgmajfault / pswpin rate is the same demand
#   signal MEXT would have to serve. memory.high THROTTLES; memory.max OOM-kills,
#   which would end the run instead of measuring it.
#   A swap device is required for the pages to go somewhere — if the customer has
#   no swap, this measures refaults of file-backed pages only and will UNDERSTATE
#   f for an anonymous-heavy workload. The script says so when that applies.
#
# Usage:
#   sudo ./21_gate2_cdr.sh --cmd "./my_app args" --target-dram-gb 384 [--duration 300]
#   sudo ./21_gate2_cdr.sh --pid 1234 --target-dram-gb 384        (already running)
#
# Options: --nvme /dev/nvmeXn1 (measure B there) | --bandwidth-gbps N (skip fio)

set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../_lib.sh
source "${HERE}/_lib.sh"

CMD=""; PID=""; TARGET=""; DURATION=300; NVME=""; BGBPS=""; LAT_US="${LAT_US:-128}"
while [ $# -gt 0 ]; do
  case "$1" in
    --cmd) CMD="$2"; shift 2 ;;
    --pid) PID="$2"; shift 2 ;;
    --target-dram-gb) TARGET="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --nvme) NVME="$2"; shift 2 ;;
    --bandwidth-gbps) BGBPS="$2"; shift 2 ;;
    -h|--help) sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done
[ -n "$TARGET" ] || die "need --target-dram-gb (the DRAM you intend to run with)"
[ "$(id -u)" -eq 0 ] || die "must run as root (creates a cgroup, reads counters)"
[ -n "$CMD" ] || [ -n "$PID" ] || die "need --cmd or --pid"

mkdir -p "$OUTDIR"
STAMP="$(date +%Y%m%d_%H%M%S)"
OUT="${OUTDIR}/gate2_cdr_${STAMP}.txt"

echo "=================================================================="
echo " GATE 2 — Cold Demand Ratio    target DRAM = ${TARGET} GB"
echo "   (MEXT is NOT installed; nothing here touches the kernel module)"
echo "=================================================================="

# ---- 1. measure the device ceiling B --------------------------------------
if [ -n "$BGBPS" ]; then
    B="$BGBPS"; info "using supplied NVMe bandwidth: ${B} GB/s"
elif [ -n "$NVME" ] && command -v fio >/dev/null 2>&1; then
    info "measuring NVMe read bandwidth on ${NVME} (10s, read-only, non-destructive)..."
    B=$(fio --name=b --filename="$NVME" --rw=read --bs=128k --iodepth=32 --ioengine=libaio \
            --direct=1 --runtime=10 --time_based --output-format=json 2>/dev/null \
        | awk -F'[:,]' '/"bw_bytes"/{print $2/1e9; exit}')
    [ -n "$B" ] || { B=6.0; warn "fio parse failed; assuming ${B} GB/s"; }
    info "measured B = ${B} GB/s"
else
    B=6.0
    warn "no fio / no --nvme: assuming B=${B} GB/s (Gen4 x4 class). MEASURE IT for a real report."
fi

# ---- 2. squeeze the app to the target DRAM and count faults ---------------
CG=/sys/fs/cgroup/mext_gate2
have_swap=$(swapon --show=NAME --noheadings 2>/dev/null | grep -vc '^/dev/mext' || echo 0)
[ "${have_swap:-0}" -gt 0 ] || warn "no swap device: anonymous pages cannot be evicted, so f will be UNDERSTATED.
        For an anonymous-heavy workload add a temporary swap file, or treat the result as a LOWER BOUND."

mkdir -p "$CG" 2>/dev/null || die "cannot create cgroup ${CG} (cgroup v2 required)"
# memory.high throttles + reclaims. memory.max would OOM-kill and end the run.
echo $(( TARGET * 1024 * 1024 * 1024 )) > "$CG/memory.high" 2>/dev/null \
    || die "cannot set memory.high — is this cgroup v2? (mount | grep cgroup2)"

cleanup() {
    [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null || true
    sleep 1; rmdir "$CG" 2>/dev/null || true
}
trap cleanup EXIT

if [ -z "$PID" ]; then
    info "launching under the ${TARGET} GB budget: ${CMD}"
    # shellcheck disable=SC2086
    ( echo $BASHPID > "$CG/cgroup.procs"; exec $CMD ) & PID=$!
    sleep 15
else
    echo "$PID" > "$CG/cgroup.procs" || die "cannot move pid ${PID} into the cgroup"
    info "moved pid ${PID} into the ${TARGET} GB budget"
fi
kill -0 "$PID" 2>/dev/null || die "workload is not running"

rd() { awk -v k="$2" '$1==k{print $2}' "$1" 2>/dev/null | head -1; }
majf() { awk '/^pgmajfault /{print $2}' "$CG/memory.stat" 2>/dev/null; }
pswpin() { awk '/^pswpin/{print $2}' /proc/vmstat; }

info "observing for ${DURATION}s under memory pressure..."
M0=$(majf); S0=$(pswpin); T0=$(date +%s)
sleep "$DURATION"
M1=$(majf); S1=$(pswpin); T1=$(date +%s)
ELAPSED=$(( T1 - T0 ))

D_MAJ=$(( ${M1:-0} - ${M0:-0} ))
D_SWP=$(( ${S1:-0} - ${S0:-0} ))
# Use whichever signal is larger: swap-ins for anonymous, major faults for file.
FAULTS=$(( D_SWP > D_MAJ ? D_SWP : D_MAJ ))
F=$(awk -v n="$FAULTS" -v t="$ELAPSED" 'BEGIN{printf "%.0f", n/t}')
DEMAND=$(awk -v f="$F" 'BEGIN{printf "%.4f", f*4096/1e9}')
CDR=$(awk -v d="$DEMAND" -v b="$B" 'BEGIN{printf "%.4f", d/b}')
NTHREADS=$(ls /proc/"$PID"/task 2>/dev/null | wc -l); [ "$NTHREADS" -gt 0 ] || NTHREADS=1
PEN=$(awk -v f="$F" -v l="$LAT_US" -v n="$NTHREADS" 'BEGIN{printf "%.3f", 1 + f*l/1e6/n}')

# ---- 3. verdict ------------------------------------------------------------
if   awk -v c="$CDR" 'BEGIN{exit !(c < 0.1)}';  then GATE="PROCEED"; BAND="parity to single-digit degradation"
elif awk -v c="$CDR" 'BEGIN{exit !(c < 0.5)}';  then GATE="CAPACITY-ONLY"; BAND="~1.2x to 2x slower"
elif awk -v c="$CDR" 'BEGIN{exit !(c < 1.0)}';  then GATE="MARGINAL"; BAND="2x or worse, queueing sets in"
else                                                 GATE="STOP"; BAND="catastrophic (our zipf run: 331x)"
fi

{
echo "### GATE 2 — Cold Demand Ratio"
echo "utc=$(date -u +%Y-%m-%dT%H:%M:%SZ) host=$(hostname) pid=${PID}"
echo "target_dram_gb=${TARGET} duration_s=${ELAPSED} threads=${NTHREADS}"
echo "nvme_bandwidth_gbps=${B} latency_us=${LAT_US}"
echo "pgmajfault_delta=${D_MAJ} pswpin_delta=${D_SWP} faults_used=${FAULTS}"
echo "cold_fault_rate_per_s=${F} cold_demand_gbps=${DEMAND}"
echo "CDR=${CDR}"
echo "predicted_penalty_TC0=${PEN}"
echo "gate=${GATE}"
} > "$OUT"

cat <<EOF

  cold fault rate  f = ${F} /s
  cold demand        = ${DEMAND} GB/s
  device ceiling   B = ${B} GB/s
  ------------------------------------------------
  CDR = f x 4096 / B = ${CDR}
  ------------------------------------------------

  PREDICTION (assuming the predictor contributes NOTHING, TC=0):
      penalty = 1 + f x L / threads = ${PEN}x
      i.e. expect roughly $(awk -v p="$PEN" 'BEGIN{printf "%.0f", 100/p}')% of all-DRAM performance.
  This is a FLOOR on performance, not a target: any real prediction makes it better.

  GATE: ${GATE} — ${BAND}

EOF

case "$GATE" in
  PROCEED)       c_grn "Proceed to install. Write the prediction above into the record BEFORE installing." ;;
  CAPACITY-ONLY) c_yel "Proceed ONLY if the goal is CAPACITY (run a job that does not fit) rather than speed." ;;
  MARGINAL)      c_yel "Marginal. Do not promise performance. Capacity may still justify it." ;;
  STOP)          c_red "STOP. Do not install. This workload demands cold bytes faster than flash can supply." ;;
esac
cat <<EOF

After install, re-measure with mext_probe.sh and compare:
    measured penalty vs predicted ${PEN}x, and TC vs the assumed 0.
  - Measured close to prediction with TC~0  -> value is fast flash + capacity, not the AI.
  - Measured better than prediction, TC high -> the predictor is doing real work.
Both are legitimate outcomes. Say which one you observed.

Saved: ${OUT}
EOF
