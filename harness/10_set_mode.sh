#!/usr/bin/env bash
#
# 10_set_mode.sh — put the box into a memory mode for the next A/B arm.
#
# This replaces the 4-command copy-paste out of README.md that was previously the
# most-repeated action in the whole evaluation:
#     limit_memory.sh -g N -u && systemctl enable|disable mextd && update-grub && reboot
# Executed dozens of times, always over SSH, always at a customer site — and a
# mistyped -g value can produce a memmap the box cannot boot from.
#
# What this adds over typing it by hand:
#   * ALWAYS dry-runs limit_memory.sh first and shows you the proposed memmap,
#     with the hex operand decoded to GiB so you see a number, not 0x5e40000000.
#   * Refuses obviously-unbootable caps (< 32 GB, or > native DRAM).
#   * Requires you to type the mode name to confirm before it touches anything.
#   * Reminds you to confirm out-of-band console/BMC access before rebooting.
#   * Records what it did to ~/mext_results/mode_changes.log.
#
# Usage:
#   ./10_set_mode.sh baseline                 # full DRAM, MEXT off
#   ./10_set_mode.sh mext5050                 # half DRAM + MEXT (equal total)
#   ./10_set_mode.sh halfdram-nomext          # half DRAM, MEXT off — the OOM control
#   ./10_set_mode.sh double                   # full DRAM + MEXT (capacity mode)
#   ./10_set_mode.sh custom --dram-gb 189 --mext-mem 300%
#
# Options:
#   --dram-gb N     visible DRAM target in GB (custom mode; overrides default)
#   --mext-mem V    mextMemory value for mextd.conf (e.g. 100%, 300%, 2x, 1T)
#   --no-reboot     apply config but do NOT reboot (you reboot manually)
#   --yes           skip the interactive confirmation (for scripted sweeps)
#   --dry-run       show everything that WOULD happen; change nothing
#
# NOTE: FAE-lab tooling, not an official MEXT deliverable. Contact MEXT support
# before hand-editing mextd.conf. Licensing is a function of visible DRAM at boot.

set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=_lib.sh
source "${HERE}/_lib.sh"

LIMIT="${LIMIT:-/opt/mext/bin/limit_memory.sh}"
MEXTD_CONF="${MEXTD_CONF:-/etc/opt/mext/mextd.conf}"

MODE="${1:-}"; shift || true
DRAM_TARGET=""; MEXT_MEM=""; DO_REBOOT=1; ASSUME_YES=0; DRY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --dram-gb)   DRAM_TARGET="$2"; shift 2 ;;
        --mext-mem)  MEXT_MEM="$2";    shift 2 ;;
        --no-reboot) DO_REBOOT=0;      shift ;;
        --yes)       ASSUME_YES=1;     shift ;;
        --dry-run)   DRY=1;            shift ;;
        *) die "unknown option: $1" ;;
    esac
done

# Half of native, rounded down to a whole GB. Note limit_memory.sh's -g operand
# is the value it hides/shows depending on version — this is why we ALWAYS
# dry-run and show you the decoded memmap before applying anything.
HALF=$(( NATIVE_DRAM_GB / 2 ))

case "$MODE" in
  baseline)         WANT_CAP="none"; WANT_MEXTD="disable"; : "${MEXT_MEM:=}" ;;
  mext5050)         WANT_CAP="${DRAM_TARGET:-$HALF}"; WANT_MEXTD="enable";  : "${MEXT_MEM:=100%}" ;;
  halfdram-nomext)  WANT_CAP="${DRAM_TARGET:-$HALF}"; WANT_MEXTD="disable"; : "${MEXT_MEM:=}" ;;
  double)           WANT_CAP="none"; WANT_MEXTD="enable";  : "${MEXT_MEM:=100%}" ;;
  custom)
      [ -n "$DRAM_TARGET" ] || die "custom mode needs --dram-gb N"
      WANT_CAP="$DRAM_TARGET"; WANT_MEXTD="enable"; : "${MEXT_MEM:=100%}" ;;
  ""|-h|--help)
      sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
  *) die "unknown mode '$MODE' (baseline|mext5050|halfdram-nomext|double|custom)" ;;
esac

# ----------------------------------------------------------- sanity bounds ----
if [ "$WANT_CAP" != "none" ]; then
    case "$WANT_CAP" in ''|*[!0-9]*) die "--dram-gb must be an integer, got '$WANT_CAP'";; esac
    [ "$WANT_CAP" -ge 32 ] || die "refusing a ${WANT_CAP}GB DRAM cap — too small to boot reliably (min 32)"
    [ "$WANT_CAP" -le "$NATIVE_DRAM_GB" ] || \
        die "refusing a ${WANT_CAP}GB cap above native DRAM (${NATIVE_DRAM_GB}GB). Set NATIVE_DRAM_GB if this box is bigger."
fi

detect_mode
echo
echo "=================================================================="
echo " Requested mode : ${MODE}"
echo "   visible DRAM : ${WANT_CAP} ${WANT_CAP:+GB}"
echo "   mextd        : ${WANT_MEXTD}"
echo "   mextMemory   : ${MEXT_MEM:-<unchanged>}"
echo "=================================================================="
print_mode

# ------------------------------------------------- dry-run limit_memory ----
# Show the proposed memmap and DECODE the hex so the operator sees GiB.
decode_memmap() {
    # memmap=<size>!<addr> — sizes are hex like 0x5e40000000
    grep -oE 'memmap=0x[0-9a-fA-F]+' <<<"$1" | while read -r m; do
        local hex="${m#memmap=}"
        printf '    %s = %s GiB\n' "$hex" "$(( hex / 1024 / 1024 / 1024 ))"
    done
}

# limit_memory.sh REFUSES to set a new cap while one already exists:
#   "Memory is already limited via bootloader configuration ... first remove"
# So any capped -> capped transition needs -r -u first. Detect that here so the
# dry-run reflects what will actually happen.
ALREADY_CAPPED="$DRAM_CAPPED"
NEED_CLEAR=0
[ "$ALREADY_CAPPED" = "yes" ] && NEED_CLEAR=1

if [ "$WANT_CAP" != "none" ]; then
    if [ -x "$LIMIT" ]; then
        if [ "$NEED_CLEAR" = "1" ]; then
            c_yel "A DRAM cap is already in place; it must be removed before a new one is set."
            echo "    Planned: ${LIMIT} -r -u   (clear)"
            echo "         then ${LIMIT} -g ${WANT_CAP} -u   (apply)"
            echo "    (the dry-run below cannot run until the existing cap is cleared)"
        else
            echo "--- DRY-RUN: ${LIMIT} -g ${WANT_CAP} (no -u; nothing applied yet) ---"
            DRYOUT="$(sudo "$LIMIT" -g "$WANT_CAP" 2>&1 || true)"
            echo "$DRYOUT"
            echo "--- decoded memmap operands (-g N = GB VISIBLE to the OS) ---"
            decode_memmap "$DRYOUT"
            echo
            c_yel "Read the decoded sizes above. If they do not match your intent, ABORT."
        fi
    else
        warn "${LIMIT} not found — cannot dry-run. Is MEXT installed?"
    fi
else
    echo "--- Will REMOVE any DRAM cap (${LIMIT} -r -u) ---"
fi

# ------------------------------------------------------------ confirmation ----
if [ "$DRY" = "1" ]; then
    c_grn "[--dry-run] Nothing was changed."
    exit 0
fi

if [ "$DO_REBOOT" = "1" ]; then
cat <<EOF

$(c_red "This will REBOOT the box.")
  Before continuing, confirm you have out-of-band access (BMC / serial console /
  Azure serial console). A bad memmap can prevent boot and you will need it.
EOF
fi

if [ "$ASSUME_YES" != "1" ]; then
    printf 'Type the mode name (%s) to proceed: ' "$MODE"
    read -r CONFIRM
    [ "$CONFIRM" = "$MODE" ] || die "aborted (typed '$CONFIRM')"
fi

# ----------------------------------------------------------------- apply ----
LOGF="${OUTDIR}/mode_changes.log"; mkdir -p "$OUTDIR"
log_change() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$LOGF"; }

if [ "$WANT_CAP" = "none" ]; then
    info "Removing DRAM cap"
    sudo "$LIMIT" -r -u
else
    # limit_memory.sh refuses to overwrite an existing cap, so clear first.
    if [ "$NEED_CLEAR" = "1" ]; then
        info "Clearing the existing DRAM cap first (limit_memory.sh -r -u)"
        sudo "$LIMIT" -r -u || die "could not clear the existing cap"
        echo "--- DRY-RUN of the new cap ---"
        DRYOUT="$(sudo "$LIMIT" -g "$WANT_CAP" 2>&1 || true)"
        echo "$DRYOUT"
        decode_memmap "$DRYOUT"
    fi
    info "Applying DRAM cap: -g ${WANT_CAP} (GB visible to the OS)"
    sudo "$LIMIT" -g "$WANT_CAP" -u || die "could not apply the DRAM cap"
fi

if [ -n "$MEXT_MEM" ] && [ -f "$MEXTD_CONF" ]; then
    CUR="$(grep -E '^[[:space:]]*mextMemory=' "$MEXTD_CONF" | tail -1 || true)"
    if [ "$CUR" != "mextMemory=${MEXT_MEM}" ]; then
        info "Setting mextMemory=${MEXT_MEM} in ${MEXTD_CONF} (was: ${CUR:-unset})"
        sudo cp -a "$MEXTD_CONF" "${MEXTD_CONF}.bak.$(date +%Y%m%d_%H%M%S)"
        if grep -qE '^[[:space:]]*mextMemory=' "$MEXTD_CONF"; then
            sudo sed -i -E "s|^[[:space:]]*mextMemory=.*|mextMemory=${MEXT_MEM}|" "$MEXTD_CONF"
        else
            echo "mextMemory=${MEXT_MEM}" | sudo tee -a "$MEXTD_CONF" >/dev/null
        fi
    fi
fi

info "systemctl ${WANT_MEXTD} mextd"
sudo systemctl "$WANT_MEXTD" mextd || warn "systemctl ${WANT_MEXTD} mextd returned non-zero"

info "update-grub"
sudo update-grub

log_change "mode=${MODE} dram=${WANT_CAP} mextd=${WANT_MEXTD} mextMemory=${MEXT_MEM:-unchanged} reboot=${DO_REBOOT}"

cat <<EOF

$(c_grn "Configuration applied.") Logged to ${LOGF}

After reboot, VERIFY before running any arm:
    free -g
    ${MEXT_STATUS}
    ./01_preflight.sh ${MODE}
EOF

if [ "$DO_REBOOT" = "1" ]; then
    c_yel "Rebooting in 10s — Ctrl-C to cancel."
    sleep 10
    sudo reboot
else
    c_yel "--no-reboot given. Changes take effect only after: sudo reboot"
fi
