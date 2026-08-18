#!/usr/bin/env bash
#
# _lib.sh — shared helpers for the MEXT FAE harness. Sourced, never executed.
#
# Everything that more than one runner needs lives here: memory-mode detection,
# the arm guard, proof capture, and the run manifest. Before this existed each
# runner had its own copy of the detection logic and they had drifted — 04 checked
# the DRAM/MEXT ratio, 05/06/07 only checked whether mextd was running, which let
# a Memory-Doubling box be recorded as a 50/50 arm.
#
# Usage:  source "$(dirname "$0")/_lib.sh"

# ---------------------------------------------------------------- config ----
MEXT_STATUS="${MEXT_STATUS:-/opt/mext/bin/mext_status.sh}"
OUTDIR="${OUTDIR:-$HOME/mext_results}"
# Full native DRAM of this box in GB, used to tell a DRAM-capped arm from an
# uncapped one. Override per-box: NATIVE_DRAM_GB=1024 ./07_run_compute.sh ...
NATIVE_DRAM_GB="${NATIVE_DRAM_GB:-755}"

# --------------------------------------------------------------- logging ----
c_red()  { printf '\033[31m%s\033[0m\n' "$*"; }
c_grn()  { printf '\033[32m%s\033[0m\n' "$*"; }
c_yel()  { printf '\033[33m%s\033[0m\n' "$*"; }
die()    { c_red "[FATAL] $*" >&2; exit 1; }
warn()   { c_yel "[WARN]  $*" >&2; }
info()   { printf '[INFO]  %s\n' "$*"; }

# ------------------------------------------------------------ tmux nudge ----
# The README says "always run in tmux" in four places and nothing enforced it.
# A dropped SSH session kills a 12-minute run and wastes a reboot cycle.
require_tmux() {
    [ -n "${TMUX:-}" ] && return 0
    [ "${MEXT_ALLOW_NO_TMUX:-0}" = "1" ] && { warn "not in tmux (MEXT_ALLOW_NO_TMUX=1)"; return 0; }
    # `tmux new-session -d "cmd"` runs cmd under sh, which does NOT inherit $TMUX
    # even though the process genuinely is inside a tmux pane. Walk the parent
    # chain: if tmux is an ancestor, the run is already protected from an SSH drop.
    if command -v pgrep >/dev/null 2>&1; then
        local _p=$PPID _n=0
        while [ "${_p:-0}" -gt 1 ] && [ "$_n" -lt 12 ]; do
            case "$(cat "/proc/${_p}/comm" 2>/dev/null)" in
                tmux*|tmux:*) return 0 ;;
            esac
            _p=$(awk '{print $4}' "/proc/${_p}/stat" 2>/dev/null)
            _n=$((_n+1))
        done
    fi
    cat >&2 <<EOF
$(c_red "[REFUSING TO RUN] Not inside tmux.")

  Runs take minutes to hours. An SSH drop kills a foreground job and costs you
  a reboot cycle to redo the arm.

      tmux new -s mext          # start (or: tmux attach -t mext)
      cd $(pwd) && $0 $*
      # Ctrl+b then d to detach

  To override (not recommended):  MEXT_ALLOW_NO_TMUX=1 $0 $*
EOF
    exit 1
}

# -------------------------------------------------- memory-mode detection ----
# Parse "<num> <TB|GB|MB>" out of a mext_status.sh line and normalize to GB.
# The old inline version did gsub(/[^0-9.]/,"") + int(), which DELETES the unit
# rather than converting it: "1.5 TB" came out as 1, so a Memory-Doubling box
# passed the baseline "no MEXT memory" guard. Portable 2-arg match() so this
# works under mawk as well as gawk.
status_gb() {
    [ -x "$MEXT_STATUS" ] || return 0
    "$MEXT_STATUS" 2>/dev/null | awk -v pat="$1" '
        $0 ~ pat {
            if (match($0, /[0-9]+(\.[0-9]+)?[ \t]*(TB|GB|MB)/)) {
                tok = substr($0, RSTART, RLENGTH)
                v = tok + 0
                if      (tok ~ /TB/) v *= 1024
                else if (tok ~ /MB/) v /= 1024
                printf "%d\n", v + 0.5
                exit
            }
        }' || true
}

DRAM_GB=""; MEXT_GB=""; TOTAL_GB=""; MEXTD_ACTIVE="no"

detect_mode() {
    TOTAL_GB=$(free -g | awk '/^Mem:/ {print $2}')
    systemctl is-active --quiet mextd 2>/dev/null && MEXTD_ACTIVE="yes" || MEXTD_ACTIVE="no"
    DRAM_GB=$(status_gb 'Memory from DRAM')
    MEXT_GB=$(status_gb 'MEXT Predictive Memory')
    # memmap= on the kernel cmdline is the only positive evidence that DRAM was
    # actually capped. Without it, a "50/50" arm may just be an uncapped box.
    DRAM_CAPPED="no"
    grep -q 'memmap=' /proc/cmdline 2>/dev/null && DRAM_CAPPED="yes"
    # In the baseline arm there is no memmap, so that grep exits 1 — and being
    # the LAST command in the function it becomes detect_mode's return value,
    # which `set -e` treats as fatal. The baseline arm would die here, before
    # running anything, with no error message. Return success explicitly.
    return 0
}

print_mode() {
    cat <<EOF
==================================================================
 Detected memory state
   total (free -g)   : ${TOTAL_GB:-?} GB
   mextd active      : ${MEXTD_ACTIVE}
   DRAM  (status)    : ${DRAM_GB:-n/a} GB
   MEXT  (status)    : ${MEXT_GB:-n/a} GB
   memmap DRAM cap   : ${DRAM_CAPPED}
   native DRAM (ref) : ${NATIVE_DRAM_GB} GB
==================================================================
EOF
}

# guard_arm <baseline|mext5050>
# Refuses to run when the box is not actually in the arm being claimed. This is
# what makes "we changed exactly one variable" auditable rather than asserted.
guard_arm() {
    local arm="$1"

    if [ -z "${DRAM_GB:-}" ] || [ -z "${MEXT_GB:-}" ]; then
        if [ "${FORCE_NO_STATUS:-0}" = "1" ]; then
            warn "Cannot read DRAM/MEXT split from ${MEXT_STATUS}."
            warn "FORCE_NO_STATUS=1 — memory-composition verification is DISABLED."
            warn "Results are NOT self-auditing. Note this in your log."
        else
            die "Cannot read memory composition from ${MEXT_STATUS} (missing, not
        executable, or unrecognized output). Refusing to certify arm '${arm}'.
        Verify by hand with 'free -g' and '${MEXT_STATUS}', then re-run with
        FORCE_NO_STATUS=1 if you have confirmed the mode yourself."
        fi
    fi

    case "$arm" in
      baseline)
        [ "$MEXTD_ACTIVE" = "no" ] || die "Arm 'baseline' requires MEXT OFF, but mextd is ACTIVE."
        if [ "${MEXT_GB:-0}" -gt 10 ] 2>/dev/null; then
            die "Arm 'baseline' but mext_status reports ${MEXT_GB}GB MEXT memory still mapped.
        'systemctl stop mextd' is not enough — you need 'disable' + reboot."
        fi
        # Baseline must be UNCAPPED full DRAM, or it is not the native reference.
        if [ "$DRAM_CAPPED" = "yes" ]; then
            die "Arm 'baseline' but /proc/cmdline still carries a memmap= DRAM cap.
        Run: sudo /opt/mext/bin/limit_memory.sh -r -u && sudo update-grub && sudo reboot"
        fi
        ;;
      mext5050)
        [ "$MEXTD_ACTIVE" = "yes" ] || die "Arm 'mext5050' requires MEXT ON, but mextd is INACTIVE."
        # THE check that 05/06/07 were missing: without a memmap cap the DRAM was
        # never halved, so this is Memory-Doubling, not 50/50, and a 520GB region
        # fits entirely in DRAM — the arm would measure nothing and look fast.
        if [ "$DRAM_CAPPED" != "yes" ]; then
            die "Arm 'mext5050' but no memmap= DRAM cap on /proc/cmdline.
        DRAM was never reduced — this is Memory-Doubling, not 50/50.
        A 50/50 arm must cap DRAM: sudo limit_memory.sh -g <half> -u && update-grub && reboot"
        fi
        if [ -n "${DRAM_GB:-}" ] && [ "${DRAM_GB}" -ge $(( NATIVE_DRAM_GB * 80 / 100 )) ] 2>/dev/null; then
            die "Arm 'mext5050' but DRAM=${DRAM_GB}GB is >=80% of native ${NATIVE_DRAM_GB}GB.
        DRAM was not halved. This is Memory-Doubling, not 50/50."
        fi
        if [ -n "${DRAM_GB:-}" ] && [ -n "${MEXT_GB:-}" ] && [ "${MEXT_GB}" -gt 0 ] 2>/dev/null; then
            local hi lo ratio
            hi=$(( DRAM_GB > MEXT_GB ? DRAM_GB : MEXT_GB ))
            lo=$(( DRAM_GB < MEXT_GB ? DRAM_GB : MEXT_GB ))
            ratio=$(( hi * 100 / lo ))
            [ "$ratio" -le 133 ] || die "DRAM=${DRAM_GB} MEXT=${MEXT_GB} is not a 50/50 split (ratio ${ratio}%)."
        fi
        ;;
      *) die "Unknown arm '$arm' (use: baseline | mext5050)" ;;
    esac
    c_grn "[OK] Box is genuinely in arm '${arm}'."
}

# ------------------------------------------------------------ artifacts ----
# capture_proof <tag> <arm>  -> echoes the proof file path
capture_proof() {
    local tag="$1" arm="$2" stamp="${3:-$(date +%Y%m%d_%H%M%S)}"
    local proof="${OUTDIR}/${tag}_${arm}_proof_${stamp}.txt"
    mkdir -p "$OUTDIR"
    {
      echo "### ${tag} ARM=${arm}"
      echo "### date (box, UTC): $(date -u)"
      echo "### host: $(hostname)"
      echo "----- free -g -----";        free -g
      echo "----- /proc/cmdline -----";  cat /proc/cmdline
      echo "----- mext_status.sh -----"; [ -x "$MEXT_STATUS" ] && "$MEXT_STATUS" 2>/dev/null || echo "n/a"
      echo "----- swap -----";           swapon --show 2>/dev/null || echo "none"
      echo "----- THP -----";            cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo "n/a"
    } > "$proof" 2>&1
    echo "$proof"
}

# write_manifest <json_path> <k=v> ...
# A machine-readable record of every run so a report can be regenerated without
# re-parsing prose proof files.
write_manifest() {
    local path="$1"; shift
    mkdir -p "$(dirname "$path")"
    {
      echo "{"
      printf '  "host": "%s",\n'          "$(hostname)"
      printf '  "utc": "%s",\n'           "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      printf '  "kernel": "%s",\n'        "$(uname -r)"
      printf '  "total_gb": %s,\n'        "${TOTAL_GB:-0}"
      printf '  "dram_gb": %s,\n'         "${DRAM_GB:-0}"
      printf '  "mext_gb": %s,\n'         "${MEXT_GB:-0}"
      printf '  "mextd_active": "%s",\n'  "${MEXTD_ACTIVE}"
      printf '  "dram_capped": "%s",\n'   "${DRAM_CAPPED:-unknown}"
      printf '  "cmdline": "%s"'          "$(tr -d '\n' < /proc/cmdline | sed 's/"/\\"/g')"
      for kv in "$@"; do
        printf ',\n  "%s": "%s"' "${kv%%=*}" "${kv#*=}"
      done
      echo ""
      echo "}"
    } > "$path"
}

# append_index <csv> <tag> <arm> <note>
# ~/mext_results had no index; artifacts accumulated with no way to group them.
append_index() {
    mkdir -p "$OUTDIR"
    local idx="${OUTDIR}/INDEX.csv"
    [ -f "$idx" ] || echo "utc,tag,arm,dram_gb,mext_gb,total_gb,csv,note" > "$idx"
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ),$1,$2,${DRAM_GB:-},${MEXT_GB:-},${TOTAL_GB:-},$(basename "$3"),$4" >> "$idx"
}

# ------------------------------------------------------------- build ----
# Rebuild a C workload when the source is newer than the binary. Previously the
# binary was only built if entirely absent, so editing the .c file silently
# benchmarked the stale binary.
build_if_stale() {
    local bin="$1" src="$2"; shift 2
    if [ ! -x "$bin" ] || [ "$src" -nt "$bin" ]; then
        info "Building $(basename "$bin") from $(basename "$src")..."
        gcc -O3 -march=native -fopenmp -o "$bin" "$src" "$@" || die "build failed: $src"
    fi
}
