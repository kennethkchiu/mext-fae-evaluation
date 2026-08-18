#!/usr/bin/env bash
#
# 03_compare.sh — Summarize baseline-vs-MEXT results into one comparison table
# the FAE can screenshot. Averages the KEPT runs (run #1 discarded) per mode.
#
# SCHEMA-AWARE. The four runners write four different CSV layouts into the same
# results directory:
#     02/04 (GAPBS)  : run,kept,elapsed_s,peak_rss_gb[,exit_code,status]
#     05    (zipf)   : run,kept,time_s,accesses_per_s
#     06    (seq)    : run,kept,time_s,cold_sweep_GBps
#     07    (compute): run,kept,time_s,accesses_per_s,est_GFLOPS,cold_hits
# An earlier version averaged column 4 unconditionally and printed it under a
# fixed "avg_peak_GB" heading, so a seq run's 24.4 GB/s was reported as 24.4 GB
# of peak RSS -- a plausible-looking number nobody would catch by eye. Headers
# are now matched EXACTLY: an unrecognized schema prints a visible SKIP row
# instead of being silently averaged into the table.
#
# Usage:  ./03_compare.sh [results_dir]   (default: ~/mext_results)

set -euo pipefail
OUTDIR="${1:-$HOME/mext_results}"

shopt -s nullglob
ALL=( "${OUTDIR}"/*.csv )
# INDEX.csv is the run index written by _lib.sh, not a result file.
CSVS=(); for f in "${ALL[@]}"; do [ "$(basename "$f")" = "INDEX.csv" ] || CSVS+=("$f"); done

if [ ${#CSVS[@]} -eq 0 ]; then
    echo "No result CSVs in ${OUTDIR}. Run an arm first (e.g. ./07_run_compute.sh baseline 3)." >&2
    exit 1
fi

printf "%-26s %-7s %-13s %-15s %-9s %s\n" \
       "mode/workload" "kept_n" "avg_time_s" "avg_metric" "metric" "notes"
printf "%-26s %-7s %-13s %-15s %-9s %s\n" \
       "--------------------------" "------" "------------" "--------------" "--------" "-----"

for f in "${CSVS[@]}"; do
    base="$(basename "${f}" .csv)"
    hdr="$(head -1 "$f" | tr -d '\r')"

    case "$hdr" in
      "run,kept,elapsed_s,peak_rss_gb")                          c4=4; unit="peak_GB" ;;
      "run,kept,elapsed_s,peak_rss_gb,exit_code,status")         c4=4; unit="peak_GB" ;;
      "run,kept,time_s,accesses_per_s")                          c4=4; unit="acc/s"   ;;
      "run,kept,time_s,cold_sweep_GBps")                         c4=4; unit="GB/s"    ;;
      "run,kept,time_s,accesses_per_s,est_GFLOPS,cold_hits")     c4=5; unit="GFLOPS"  ;;
      *)
        printf "%-26s %-7s %-13s %-15s %-9s %s\n" \
               "$base" "-" "SKIP" "unknown schema" "-" "$hdr"
        echo "SKIP unknown schema: $f ($hdr)" >&2
        continue ;;
    esac

    awk -F, -v name="$base" -v c4="$c4" -v unit="$unit" '
        NR>1 && $2=="yes" {
            # A blank metric is a failed run, not a zero. Averaging it in would
            # silently deflate the mean.
            if ($3 == "" || $(c4) == "") { bad++; next }
            n++; te+=$3; tr+=$(c4)
        }
        NR>1 && ($2=="FAILED" || $6=="oom" || $6=="error") { bad++ }
        END {
            note = ""
            if (bad > 0) note = bad " failed/blank run(s) EXCLUDED"
            if (n == 1)  note = note (note ? "; " : "") "n=1: unreplicated, no variance"
            if (n>0) printf "%-26s %-7d %-13.2f %-15.2f %-9s %s\n", name, n, te/n, tr/n, unit, note;
            else     printf "%-26s %-7d %-13s %-15s %-9s %s\n",     name, 0, "n/a", "n/a", unit, note;
        }' "$f"
done

cat <<'EOF'

------------------------------------------------------------------
Reading the table:
  * avg_time_s is always wall-clock seconds and IS comparable across arms of
    the SAME workload. It is NOT comparable across different workloads.
  * avg_metric means whatever the 'metric' column says. Only rows marked
    peak_GB report memory footprint; acc/s, GB/s and GFLOPS are throughput.
  * Compare like with like -- baseline vs mext5050 of the same workload:
      Same total memory, lower DRAM (50/50 vs baseline):
        avg_time_s close to baseline -> "half the DRAM, ~same speed".
      Workload too big for baseline DRAM:
        baseline OOMs / is absent, MEXT run completes -> "run bigger, no new HW".
  * kept_n is how many runs were averaged after discarding run #1. kept_n=1 is a
    single unreplicated measurement -- do not put it on a slide without saying so.
Always cross-check the *_proof_*.txt and *_manifest.json files, which record the
memory composition each run actually executed under.
------------------------------------------------------------------
EOF
