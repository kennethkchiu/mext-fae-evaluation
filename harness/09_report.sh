#!/usr/bin/env bash
#
# 09_report.sh — build one Markdown report from everything in the results dir.
#
# Previously the deck was assembled by hand: read CSVs, copy numbers into
# RESULTS_LOG.md, retype them into slides. Three transcription steps, each a
# chance to put a wrong number in front of a customer. This produces a single
# dated artifact that pairs baseline against mext5050 automatically and computes
# the ratios, so the deck is transcribed from ONE place.
#
# It reports only what is in the files. Missing arms are shown as MISSING rather
# than omitted — an absent control is exactly the thing you must not overlook.
#
# Usage:  ./09_report.sh [results_dir] [> report.md]

set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"
DIR="${1:-$OUTDIR}"
[ -d "$DIR" ] || { echo "no results dir: $DIR" >&2; exit 1; }

# avg_kept <csv> <time_col> -> mean of kept runs, or empty
avg_kept() {
    awk -F, -v c="$2" 'NR>1 && $2=="yes" && $c != "" { n++; s+=$c } END { if(n>0) printf "%.2f", s/n }' "$1"
}
n_kept() {
    awk -F, 'NR>1 && $2=="yes" && $3 != "" { n++ } END { print n+0 }' "$1"
}
# newest file matching a glob, or empty
newest() { ls -1t $1 2>/dev/null | head -1; }

# Newest file that actually CONTAINS a kept run. Plain `newest` picks the most
# recent file, which on a real box is often an aborted run with a header and no
# rows — that made a completed arm report as MISSING and hid real data.
newest_with_data() {
    local f
    for f in $(ls -1t $1 2>/dev/null); do
        [ "$(n_kept "$f")" -gt 0 ] 2>/dev/null && { echo "$f"; return; }
    done
}

cat <<EOF
# MEXT FAE Lab — Results Report

Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ) on $(hostname)
Source: \`${DIR}\`

> Auto-generated from the result CSVs by \`09_report.sh\`. Every number here is
> traceable to a CSV plus a \`*_proof_*.txt\` recording the memory composition
> that run actually executed under. Do not hand-edit; re-run the script.

EOF

# ------------------------------------------------------------ A/B summary ----
echo "## A/B summary (kept runs only; run #1 discarded as warm-up)"
echo
printf '| Workload | Baseline (s) | n | MEXT 50/50 (s) | n | MEXT vs baseline | Verdict |\n'
printf '|---|---|---|---|---|---|---|\n'

emit_pair() { # emit_pair <label> <glob-base> <glob-mext> <time_col>
    local label="$1" gb="$2" gm="$3" col="$4"
    local fb fm ab am ratio verdict nb nm
    fb="$(newest_with_data "$gb")"; fm="$(newest_with_data "$gm")"
    ab=""; am=""; nb=0; nm=0
    [ -n "$fb" ] && { ab="$(avg_kept "$fb" "$col")"; nb="$(n_kept "$fb")"; }
    [ -n "$fm" ] && { am="$(avg_kept "$fm" "$col")"; nm="$(n_kept "$fm")"; }

    if [ -n "$ab" ] && [ -n "$am" ]; then
        ratio="$(awk -v b="$ab" -v m="$am" 'BEGIN{ if(m>0) printf "%.0f%% of baseline (%.2fx slower)", b/m*100, m/b }')"
        verdict="$(awk -v b="$ab" -v m="$am" 'BEGIN{ r=b/m*100;
            if (r>=88) print "PARITY";
            else if (r>=60) print "degraded";
            else print "MEXT much slower" }')"
    else
        ratio="—"; verdict="incomplete pair"
    fi
    printf '| %s | %s | %s | %s | %s | %s | %s |\n' \
        "$label" "${ab:-MISSING}" "$nb" "${am:-MISSING}" "$nm" "$ratio" "$verdict"
}

emit_pair "compute_mem (compute-bound)" "$DIR/compute_baseline_*.csv" "$DIR/compute_mext5050_*.csv" 3
emit_pair "GAPBS (full sweep)"          "$DIR/baseline_*_*.csv"       "$DIR/mext5050_*_*.csv"       3
emit_pair "zipf (random skew)"          "$DIR/zipf_baseline_*.csv"    "$DIR/zipf_mext5050_*.csv"    3
emit_pair "seq (streaming)"             "$DIR/seq_baseline_*.csv"     "$DIR/seq_mext5050_*.csv"     3

cat <<'EOF'

`PARITY` means >=88% of baseline — the low end of the band MEXT's own EDA
whitepaper reports at 50% DRAM. It is a threshold for discussion, not a
pass/fail grade.

EOF

# --------------------------------------------------------------- controls ----
echo "## Controls"
echo
OOM="$(newest "$DIR/oomctl-*_manifest_*.json")"
if [ -n "$OOM" ]; then
    RC=$(grep -o '"exit_code": *"[^"]*"' "$OOM" | cut -d'"' -f4)
    WL=$(grep -o '"workload": *"[^"]*"'  "$OOM" | cut -d'"' -f4)
    EL=$(grep -o '"elapsed_s": *"[^"]*"' "$OOM" | cut -d'"' -f4)
    VD=$(grep -o '"visible_dram_gb": *"[^"]*"' "$OOM" | cut -d'"' -f4)
    # A refused allocation is as valid a control result as an OOM-kill: without
    # MEXT the job does not merely die partway, it cannot start at all.
    ALLOC_REFUSED=0
    grep -qiE "cannot allocate memory|malloc|bad_alloc" \
        "$(dirname "$OOM")"/oomctl-*_"$(basename "$OOM" | sed 's/.*_manifest_//;s/\.json//')".txt 2>/dev/null \
        && ALLOC_REFUSED=1
    grep -rqiE "cannot allocate memory" "$DIR"/oomctl-*.txt 2>/dev/null && ALLOC_REFUSED=1

    case "$RC" in
      137|139) echo "- **Reduced-DRAM, no-MEXT control (${WL}): OOM-KILLED** after ${EL}s at ${VD} GB visible DRAM (rc=${RC}). The job cannot run without MEXT." ;;
      0)       echo "- **Control did NOT fail** (${WL} completed in ${EL}s at ${VD} GB). The region fits in reduced DRAM — this run does NOT support an OOM claim." ;;
      *)
        if [ "$ALLOC_REFUSED" = "1" ]; then
            echo "- **Reduced-DRAM, no-MEXT control (${WL}): ALLOCATION REFUSED** at ${VD} GB visible DRAM."
            echo "  \`malloc()\` was refused for the full region — without MEXT the job cannot even start."
            echo "  This is a stronger result than a mid-run OOM: the workload is impossible, not just slower."
        else
            echo "- Control (${WL}) exited rc=${RC} after ${EL}s — not a clean OOM. Inspect before citing."
        fi ;;
    esac
else
    echo "- **MISSING: reduced-DRAM no-MEXT control.** Without it, \"the job dies without MEXT\" is unproven"
    echo "  for this workload. Run: \`./10_set_mode.sh halfdram-nomext\` then \`./08_run_oom_control.sh compute\`."
fi
echo

# ---------------------------------------------------------------- sweeps ----
SWEEPS=$(ls -1 "$DIR"/sweep_*_*.csv 2>/dev/null || true)
if [ -n "$SWEEPS" ]; then
    echo "## Sensitivity sweeps"
    echo
    for P in cold_pct flops hot_gb; do
        SB="$(newest "$DIR/sweep_${P}_baseline_*.csv")"
        SM="$(newest "$DIR/sweep_${P}_mext5050_*.csv")"
        [ -n "$SB$SM" ] || continue
        echo "### ${P}"
        echo
        printf '| %s | baseline (s) | MEXT 50/50 (s) | %% of baseline |\n' "$P"
        printf '|---|---|---|---|\n'
        # union of values present in either arm
        { [ -n "$SB" ] && awk -F, 'NR>1{print $2}' "$SB"
          [ -n "$SM" ] && awk -F, 'NR>1{print $2}' "$SM"; } | sort -g -u | while read -r v; do
            [ -n "$v" ] || continue
            b=""; m=""
            [ -n "$SB" ] && b=$(awk -F, -v v="$v" 'NR>1 && $2==v && $4=="yes" && $5!="" {n++;s+=$5} END{if(n)printf "%.2f",s/n}' "$SB")
            [ -n "$SM" ] && m=$(awk -F, -v v="$v" 'NR>1 && $2==v && $4=="yes" && $5!="" {n++;s+=$5} END{if(n)printf "%.2f",s/n}' "$SM")
            pct="—"
            [ -n "$b" ] && [ -n "$m" ] && pct=$(awk -v b="$b" -v m="$m" 'BEGIN{if(m>0)printf "%.0f%%", b/m*100}')
            printf '| %s | %s | %s | %s |\n' "$v" "${b:-—}" "${m:-—}" "$pct"
        done
        echo
        echo "The crossover — where MEXT falls below ~80% of baseline — is the honest"
        echo "boundary of applicability for this parameter."
        echo
    done
fi

# ------------------------------------------------------------ environment ----
echo "## Environment (most recent proof capture)"
echo
LASTP="$(newest "$DIR/*_proof_*.txt")"
if [ -n "$LASTP" ]; then
    echo '```'
    sed -n '1,24p' "$LASTP"
    echo '```'
    echo
    echo "_Full proof: \`$(basename "$LASTP")\`_"
else
    echo "_No proof files found._"
fi
echo

# ------------------------------------------------------------- artifacts ----
echo "## Artifact index"
echo
if [ -f "$DIR/INDEX.csv" ]; then
    echo '```'
    column -s, -t "$DIR/INDEX.csv" 2>/dev/null || cat "$DIR/INDEX.csv"
    echo '```'
else
    echo "_No INDEX.csv yet — it is written by runs using the current harness._"
fi

cat <<'EOF'

## Reading this report honestly

- `compute_mem` is a synthetic proxy written for this evaluation, not a customer
  workload. Its result demonstrates a mechanism; it does not predict any
  particular design's runtime.
- A row with n=1 is a single unreplicated measurement. Do not quote it to two
  significant figures.
- Only compare arms of the SAME workload. Different workloads have different
  absolute runtimes and are not comparable to each other.
- Every parity claim needs its matching reduced-DRAM no-MEXT control from the
  same workload. Borrowing another workload's OOM is the most common way this
  evaluation gets misread.
EOF
