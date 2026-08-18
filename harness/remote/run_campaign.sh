#!/usr/bin/env bash
#
# run_campaign.sh — drive a full MEXT A/B campaign on a remote lab box over SSH.
#
# THE PROBLEM THIS SOLVES. A complete campaign is three arms, and each arm needs
# a different memory mode, and every mode change needs a REBOOT. So the driver
# cannot be a single SSH session: the connection dies partway through, by design.
# This script is therefore a RESUMABLE STATE MACHINE. It records progress in a
# state file on the remote box, and after each reboot it reconnects, reads the
# state, and continues from the next step. Re-running it after any interruption
# (dropped Wi-Fi, closed laptop, killed terminal) resumes rather than restarts.
#
# Each arm runs inside a detached tmux session ON THE REMOTE BOX, so the workload
# keeps running even if your SSH connection drops mid-benchmark.
#
# WHAT IT WILL AND WILL NOT DO UNATTENDED
#   Runs unattended : preflight, workloads, comparison, report, artifact pull.
#   Asks first      : every reboot and every memmap/DRAM change (--yes overrides,
#                     but read the warning below before you use it).
#
# !! BOOT RISK !! A bad memmap= can leave the box unable to boot. You need
# out-of-band recovery (BMC / iDRAC / iLO / Azure serial console) BEFORE running
# this. No script can recover a box that will not POST.
#
# Usage:
#   ./run_campaign.sh --host 10.1.2.3 --user amd [options]
#
# Options:
#   --host H          target hostname or IP                     (required)
#   --user U          ssh user                                  (required)
#   --key FILE        ssh private key (else agent/password auth)
#   --native-dram N   full DRAM of the box in GB       (default: autodetect)
#   --runs N          runs per arm, #1 discarded               (default 3)
#   --arms LIST       comma list of arms to run
#                       (default: baseline,mext5050,halfdram-nomext)
#   --workload W      compute | gapbs | zipf | seq              (default compute)
#   --pull DIR        local dir for artifacts        (default ./campaign_<host>)
#   --yes             do not prompt before reboots  (SEE BOOT RISK ABOVE)
#   --status          print campaign state and exit
#   --reset           clear campaign state and start over
#   --dry-run         print the plan; change nothing
#
# Env: SSHPASS + --askpass if you must use password auth (key auth preferred).

set -uo pipefail

HOST=""; USER=""; KEY=""; NATIVE=""; RUNS=3; YES=0; DRY=0
ARMS="baseline,mext5050,halfdram-nomext"; WORKLOAD="compute"; PULL=""
ACTION="run"
REMOTE_DIR="~/mext/mext-fae-harness"
STATE="~/.mext_campaign_state"

while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST="$2"; shift 2 ;;
    --user) USER="$2"; shift 2 ;;
    --key)  KEY="$2";  shift 2 ;;
    --native-dram) NATIVE="$2"; shift 2 ;;
    --runs) RUNS="$2"; shift 2 ;;
    --arms) ARMS="$2"; shift 2 ;;
    --workload) WORKLOAD="$2"; shift 2 ;;
    --pull) PULL="$2"; shift 2 ;;
    --yes) YES=1; shift ;;
    --status) ACTION="status"; shift ;;
    --reset) ACTION="reset"; shift ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[ -n "$HOST" ] && [ -n "$USER" ] || { echo "need --host and --user (try --help)" >&2; exit 2; }
[ -n "$PULL" ] || PULL="./campaign_${HOST}"

SSHOPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10
         -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
[ -n "$KEY" ] && SSHOPTS+=(-i "$KEY")
TGT="${USER}@${HOST}"

red(){ printf '\033[31m%s\033[0m\n' "$*"; }
grn(){ printf '\033[32m%s\033[0m\n' "$*"; }
yel(){ printf '\033[33m%s\033[0m\n' "$*"; }
say(){ printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die(){ red "[FATAL] $*"; exit 1; }

rsh()  { ssh "${SSHOPTS[@]}" "$TGT" "$@"; }
rsh_t(){ ssh "${SSHOPTS[@]}" -t "$TGT" "$@"; }   # tty, for sudo prompts

# ------------------------------------------------------------------ state ----
# Remote state file: one "step=status" line per campaign step. Living on the
# REMOTE box means it survives both the reboot and this script being re-run from
# a different laptop.
state_get()  { rsh "grep -E '^$1=' $STATE 2>/dev/null | tail -1 | cut -d= -f2" 2>/dev/null; }
state_set()  { rsh "touch $STATE; sed -i '/^$1=/d' $STATE 2>/dev/null; echo '$1=$2' >> $STATE"; }
state_dump() { rsh "cat $STATE 2>/dev/null" 2>/dev/null; }

wait_for_boot() {
    local waited=0 timeout=900
    say "waiting for ${HOST} to come back up (timeout ${timeout}s)..."
    sleep 30                                   # let it actually go down first
    while [ "$waited" -lt "$timeout" ]; do
        if rsh true 2>/dev/null; then
            sleep 20                            # let systemd/mextd settle
            grn "  ${HOST} is back after ~$((waited+50))s"
            return 0
        fi
        sleep 15; waited=$((waited+15))
        printf '.'
    done
    echo
    die "${HOST} did not come back within ${timeout}s. Check BMC / serial console."
}

confirm() {
    [ "$YES" = "1" ] && return 0
    printf '%s [type yes to continue]: ' "$1"
    local a; read -r a
    [ "$a" = "yes" ] || die "aborted by operator"
}

# --------------------------------------------------------------- preflight ----
say "connecting to ${TGT}"
rsh true 2>/dev/null || die "cannot SSH to ${TGT}. Check IP, user, key, and that sshd is up.
        Try manually:  ssh ${KEY:+-i $KEY }${TGT}"
grn "  ssh OK"

case "$ACTION" in
  status) echo "--- campaign state on ${HOST} ---"; state_dump; exit 0 ;;
  reset)  rsh "rm -f $STATE"; grn "state cleared on ${HOST}"; exit 0 ;;
esac

rsh "test -d $REMOTE_DIR" || die "harness not found at ${REMOTE_DIR} on ${HOST}.
        Copy it first:  ./remote/push_harness.sh --host ${HOST} --user ${USER}"

# sudo must be non-interactive, or every reboot step blocks forever waiting on a
# password prompt that nobody is watching.
if ! rsh "sudo -n true" 2>/dev/null; then
    die "passwordless sudo is required (the campaign reboots the box unattended).
        Verify with:  ssh ${TGT} sudo -n true
        Fix with a sudoers entry for ${USER}, or run the campaign attended."
fi
grn "  passwordless sudo OK"

if [ -z "$NATIVE" ]; then
    # Read total DRAM from a mode with no cap if possible; else current total.
    NATIVE=$(rsh "free -g | awk '/^Mem:/{print \$2}'")
    say "autodetected native DRAM: ${NATIVE} GB (override with --native-dram)"
fi
HALF=$(( NATIVE / 2 ))

IFS=',' read -ra ARM_LIST <<< "$ARMS"

cat <<EOF

==================================================================
 MEXT campaign plan
   target        : ${TGT}
   harness       : ${REMOTE_DIR}
   native DRAM   : ${NATIVE} GB  (half = ${HALF} GB)
   workload      : ${WORKLOAD}
   runs per arm  : ${RUNS}  (run #1 discarded)
   arms          : ${ARM_LIST[*]}
   artifacts to  : ${PULL}
   reboots       : $(( ${#ARM_LIST[@]} ))  ($([ "$YES" = 1 ] && echo "UNATTENDED" || echo "each confirmed"))
   est. duration : ~$(( ${#ARM_LIST[@]} * (RUNS * 8 + 12) )) min
==================================================================
EOF

[ "$DRY" = "1" ] && { yel "--dry-run: nothing executed."; exit 0; }
confirm "Proceed?"

# ------------------------------------------------------------ arm executor ----
run_arm() {
    local arm="$1"
    local done_flag; done_flag="$(state_get "arm_${arm}")"
    if [ "$done_flag" = "done" ]; then
        yel "  arm '${arm}' already complete — skipping (use --reset to redo)"
        return 0
    fi

    say "=== ARM: ${arm} ==="

    # --- 1. set the mode (reboots) ---
    if [ "$(state_get "mode_${arm}")" != "set" ]; then
        local mode_args
        case "$arm" in
          baseline)        mode_args="baseline" ;;
          mext5050)        mode_args="mext5050 --dram-gb ${HALF}" ;;
          halfdram-nomext) mode_args="halfdram-nomext --dram-gb ${HALF}" ;;
          double)          mode_args="double" ;;
          *) die "unknown arm '${arm}'" ;;
        esac

        say "  dry-running the mode change (nothing applied yet)"
        rsh "cd ${REMOTE_DIR} && NATIVE_DRAM_GB=${NATIVE} ./10_set_mode.sh ${mode_args} --dry-run" \
            || die "mode dry-run failed for '${arm}'"

        confirm "  Apply mode '${arm}' and REBOOT ${HOST}?"
        state_set "mode_${arm}" "setting"
        say "  applying + rebooting"
        # The reboot kills this ssh command; a non-zero exit here is expected.
        rsh "cd ${REMOTE_DIR} && NATIVE_DRAM_GB=${NATIVE} ./10_set_mode.sh ${mode_args} --yes" || true
        wait_for_boot
        state_set "mode_${arm}" "set"
    else
        say "  mode '${arm}' already applied"
    fi

    # --- 2. preflight (must pass, or the arm is not comparable) ---
    local pf_arm="$arm"
    [ "$arm" = "halfdram-nomext" ] && pf_arm=""     # no guard case for the control
    say "  preflight"
    if ! rsh "cd ${REMOTE_DIR} && NATIVE_DRAM_GB=${NATIVE} ./01_preflight.sh ${pf_arm}"; then
        red "  PREFLIGHT FAILED for arm '${arm}'."
        red "  The box is not in a state where results would be comparable."
        die "fix the FAIL items above, then re-run this script (it will resume here)"
    fi

    # --- 3. the workload, in a detached remote tmux so an ssh drop is harmless ---
    say "  running workload (detached tmux 'mextcamp'; safe to lose connection)"
    local cmd
    if [ "$arm" = "halfdram-nomext" ]; then
        cmd="./08_run_oom_control.sh ${WORKLOAD}"
    else
        case "$WORKLOAD" in
          compute) cmd="./07_run_compute.sh ${arm} ${RUNS}" ;;
          gapbs)   cmd="./04_run_arm.sh ${arm} ${RUNS}" ;;
          zipf)    cmd="./05_run_zipf.sh ${arm} ${RUNS}" ;;
          seq)     cmd="./06_run_seq.sh ${arm} ${RUNS}" ;;
          *) die "unknown workload '${WORKLOAD}'" ;;
        esac
    fi

    local log="~/mext_results/campaign_${arm}_$(date +%Y%m%d_%H%M%S).log"
    rsh "cd ${REMOTE_DIR} && mkdir -p ~/mext_results && \
         tmux new-session -d -s mextcamp \"NATIVE_DRAM_GB=${NATIVE} ${cmd} 2>&1 | tee ${log}; echo EXIT=\\\$? >> ${log}\"" \
        || die "could not start the remote tmux session"

    # Poll rather than hold one long-lived ssh channel open.
    local waited=0
    while rsh "tmux has-session -t mextcamp 2>/dev/null"; do
        sleep 30; waited=$((waited+30))
        printf '\r    running... %dm%02ds' $((waited/60)) $((waited%60))
    done
    echo

    local rc; rc="$(rsh "grep -o 'EXIT=[0-9]*' ${log} | tail -1 | cut -d= -f2" 2>/dev/null)"
    if [ "$arm" = "halfdram-nomext" ]; then
        # For the control, an OOM-kill is SUCCESS. 08_run_oom_control.sh exits 0
        # on a kill and 1 when the job survives (which proves nothing).
        if [ "${rc:-1}" = "0" ]; then
            grn "  control confirmed: the job was OOM-killed without MEXT"
        else
            red "  control did NOT fail — the job survived at reduced DRAM."
            red "  Do not present an OOM claim from this run. Raise the region size."
        fi
    elif [ "${rc:-1}" != "0" ]; then
        red "  workload exited rc=${rc:-?} — inspect ${log}"
    else
        grn "  arm '${arm}' completed"
    fi

    state_set "arm_${arm}" "done"
}

for arm in "${ARM_LIST[@]}"; do
    run_arm "$arm"
done

# ---------------------------------------------------------------- results ----
say "=== generating report on ${HOST} ==="
rsh "cd ${REMOTE_DIR} && ./03_compare.sh | tee ~/mext_results/compare.txt" || true
rsh "cd ${REMOTE_DIR} && ./09_report.sh > ~/mext_results/report.md" || true

say "=== pulling artifacts to ${PULL} ==="
mkdir -p "$PULL"
scp "${SSHOPTS[@]}" -r "${TGT}:~/mext_results/*" "$PULL/" 2>/dev/null \
    || yel "  scp reported an error; check ${PULL}"

echo
grn "=================================================================="
grn " Campaign complete"
grn "=================================================================="
echo " Artifacts : ${PULL}"
echo " Report    : ${PULL}/report.md"
echo
[ -f "${PULL}/compare.txt" ] && cat "${PULL}/compare.txt"
cat <<EOF

Next:
  1. Read ${PULL}/report.md - check the Controls section is not MISSING.
  2. Update mext-fae-harness/RESULTS_LOG.md with the new numbers.
  3. Rebuild the deck:  python build_mext_deck.py && python build/check_deck.py

To leave the box in a usable state:
  ./remote/run_campaign.sh --host ${HOST} --user ${USER} --arms baseline --yes
EOF
