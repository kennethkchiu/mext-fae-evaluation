#!/usr/bin/env bash
#
# 09_sweep_sensitivity.sh — sweep one workload parameter and find where MEXT
# stops helping.
#
# WHY THIS MATTERS MORE THAN THE HEADLINE NUMBER.
# The evaluation's 91%-at-half-DRAM result is a SINGLE point in a 3-parameter
# space (COLD_PCT, FLOPS, HOT_GB), and three earlier workloads mapped the losing
# regions. A single tuned point invites the only question that really hurts:
# "did you pick the benchmark that worked?" A sweep answers it — it shows the
# crossover where MEXT drops below baseline instead of asserting one favourable
# configuration. It also produces the "performance vs X" curve the MEXT
# whitepaper plots.
#
# All points in a sweep run in the CURRENT memory mode. To get a ratio you run
# the same sweep twice — once per arm — and 09_report.sh pairs them up.
#
# Usage:
#   ./09_sweep_sensitivity.sh <baseline|mext5050> <param> <v1> <v2> ...
#
#   param is one of:
#     cold_pct   % of accesses hitting the cold region  (the key disclosure knob)
#     flops      FLOPs per access (compute intensity)
#     hot_gb     hot working-set size in GB
#
# Examples:
#   # Where does MEXT fall off as more accesses go to cold pages?
#   ./09_sweep_sensitivity.sh mext5050 cold_pct 0.5 1 2 5 10 25
#
#   # How compute-bound must the job be for tiering to hide behind arithmetic?
#   ./09_sweep_sensitivity.sh mext5050 flops 500 1000 2000 4000 8000
#
# Runtime warning: each point is a full run. Estimate before you start —
# 6 points x ~7 min is ~45 min per arm. ALWAYS under tmux.
#
# Env: RUNS (default 2, run #1 discarded => 1 kept point), plus the usual
#      C_GB/HOT_GB/COLD_PCT/ACC_M/FLOPS/THREADS defaults for the fixed params.

set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

ARM="${1:?usage: $0 <baseline|mext5050> <cold_pct|flops|hot_gb> <values...>}"
PARAM="${2:?need a parameter to sweep}"
shift 2
VALUES=("$@")
[ "${#VALUES[@]}" -ge 2 ] || die "give at least two values to sweep"

RUNS="${RUNS:-2}"
C_GB="${C_GB:-520}"; HOT_GB="${HOT_GB:-96}"; COLD_PCT="${COLD_PCT:-1.0}"
ACC_M="${ACC_M:-2000}"; FLOPS="${FLOPS:-4000}"; THREADS="${THREADS:-64}"
mkdir -p "$OUTDIR"

case "$PARAM" in cold_pct|flops|hot_gb) ;; *) die "unknown param '$PARAM'";; esac

require_tmux "$@"
detect_mode
print_mode
guard_arm "$ARM"

build_if_stale "${HERE}/compute_mem" "${HERE}/compute_mem.c" -lm

STAMP="$(date +%Y%m%d_%H%M%S)"
RESULT="${OUTDIR}/sweep_${PARAM}_${ARM}_${STAMP}.csv"
PROOF="$(capture_proof "sweep-${PARAM}" "$ARM" "$STAMP")"
write_manifest "${OUTDIR}/sweep_${PARAM}_${ARM}_manifest_${STAMP}.json" \
    "workload=compute-sweep" "arm=${ARM}" "param=${PARAM}" "values=${VALUES[*]}" \
    "runs_per_point=${RUNS}" "region_gb=${C_GB}" "hot_gb=${HOT_GB}" \
    "cold_pct=${COLD_PCT}" "accesses_m=${ACC_M}" "flops=${FLOPS}" "threads=${THREADS}"

# Rough runtime estimate so nobody starts a 4-hour sweep by accident.
EST=$(( ${#VALUES[@]} * RUNS * 7 ))
c_yel "About to run ${#VALUES[@]} points x ${RUNS} runs. Rough estimate: ~${EST} min."
c_yel "Detach with Ctrl+b then d; results stream to ${RESULT}"
echo

echo "param,value,run,kept,time_s,accesses_per_s,est_GFLOPS,cold_hits" > "$RESULT"

for v in "${VALUES[@]}"; do
    # Only the swept parameter varies; everything else stays at the fixed default.
    p_cold="$COLD_PCT"; p_flops="$FLOPS"; p_hot="$HOT_GB"
    case "$PARAM" in
        cold_pct) p_cold="$v" ;;
        flops)    p_flops="$v" ;;
        hot_gb)   p_hot="$v" ;;
    esac

    echo "=== ${PARAM}=${v}  (region ${C_GB}GB, hot ${p_hot}GB, cold_pct ${p_cold}, flops ${p_flops}) ==="
    for i in $(seq 1 "$RUNS"); do
        KEEP="yes"; [ "$i" -eq 1 ] && KEEP="no"
        if ! OUT=$("${HERE}/compute_mem" "$C_GB" "$p_hot" "$p_cold" "$ACC_M" "$p_flops" "$THREADS" 2>&1); then
            c_red "[FAIL] ${PARAM}=${v} run ${i}:"; echo "$OUT" | tail -3
            echo "${PARAM},${v},${i},FAILED,,,," >> "$RESULT"
            continue
        fi
        T=$(printf '%s' "$OUT" | grep -o 'time_s=[0-9.]*'         | cut -d= -f2 || true)
        A=$(printf '%s' "$OUT" | grep -o 'accesses_per_s=[0-9.]*' | cut -d= -f2 || true)
        G=$(printf '%s' "$OUT" | grep -o 'est_GFLOPS=[0-9.]*'     | cut -d= -f2 || true)
        H=$(printf '%s' "$OUT" | grep -o 'cold_hits=[0-9]*'       | cut -d= -f2 || true)
        [ -n "$T" ] || { warn "unparseable output at ${PARAM}=${v} run ${i}"; echo "${PARAM},${v},${i},FAILED,,,," >> "$RESULT"; continue; }
        printf '    run %d/%d kept=%-3s time=%ss\n' "$i" "$RUNS" "$KEEP" "$T"
        echo "${PARAM},${v},${i},${KEEP},${T},${A},${G},${H}" >> "$RESULT"
    done
done

append_index "sweep-${PARAM}" "$ARM" "$RESULT" "${#VALUES[@]} points"

echo
echo "=================================================================="
echo " Sweep complete: ${RESULT}"
echo "=================================================================="
awk -F, 'NR>1 && $4=="yes" { n[$2]++; t[$2]+=$5 }
         END { printf "  %-12s %-12s\n", "value", "avg_time_s";
               for (v in t) printf "  %-12s %-12.2f\n", v, t[v]/n[v] }' "$RESULT" | sort -g -k1
cat <<EOF

Next: run the SAME sweep in the other arm, then pair them:
    ./10_set_mode.sh $( [ "$ARM" = baseline ] && echo mext5050 || echo baseline )
    # after reboot:
    ./09_sweep_sensitivity.sh $( [ "$ARM" = baseline ] && echo mext5050 || echo baseline ) ${PARAM} ${VALUES[*]}
    ./09_report.sh

The crossover — the ${PARAM} value where MEXT drops below ~80% of baseline — is
the honest boundary of MEXT's applicability. Put THAT on the slide, not just the
single favourable point.
EOF
