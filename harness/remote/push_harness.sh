#!/usr/bin/env bash
#
# push_harness.sh — copy the harness to a lab box and verify it can run there.
#
# Run this once per box before run_campaign.sh. It copies the scripts, fixes
# line endings (the harness is edited on Windows; a CRLF in a shebang line makes
# bash fail with a baffling "bad interpreter: /usr/bin/env bash^M"), sets the
# exec bits, and runs the self-tests plus a preflight so you find out about
# problems now rather than three reboots into a campaign.
#
# Usage:
#   ./push_harness.sh --host 10.1.2.3 --user amd [--key ~/.ssh/id_ed25519]
#                     [--dest '~/mext/mext-fae-harness']

set -uo pipefail
HOST=""; USER=""; KEY=""; DEST='~/mext/mext-fae-harness'
while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST="$2"; shift 2 ;;
    --user) USER="$2"; shift 2 ;;
    --key)  KEY="$2";  shift 2 ;;
    --dest) DEST="$2"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[ -n "$HOST" ] && [ -n "$USER" ] || { echo "need --host and --user" >&2; exit 2; }

HERE="$(cd "$(dirname "$0")/.." && pwd)"
SSHOPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
[ -n "$KEY" ] && SSHOPTS+=(-i "$KEY")
TGT="${USER}@${HOST}"

grn(){ printf '\033[32m%s\033[0m\n' "$*"; }
red(){ printf '\033[31m%s\033[0m\n' "$*"; }
yel(){ printf '\033[33m%s\033[0m\n' "$*"; }

echo "==> checking ssh to ${TGT}"
ssh "${SSHOPTS[@]}" "$TGT" true || { red "cannot ssh to ${TGT}"; exit 1; }
grn "    ok"

echo "==> creating ${DEST}"
ssh "${SSHOPTS[@]}" "$TGT" "mkdir -p ${DEST}/tests ${DEST}/remote ~/mext_results"

echo "==> copying harness"
scp "${SSHOPTS[@]}" -q \
    "$HERE"/*.sh "$HERE"/*.c "$HERE"/*.md "${TGT}:${DEST}/" || { red "scp failed"; exit 1; }
scp "${SSHOPTS[@]}" -q "$HERE"/tests/*.sh  "${TGT}:${DEST}/tests/"  || true
scp "${SSHOPTS[@]}" -q "$HERE"/remote/*.sh "${TGT}:${DEST}/remote/" || true
grn "    copied"

# Windows-edited files carry CRLF; bash chokes on the shebang. Strip them.
echo "==> normalising line endings + exec bits"
ssh "${SSHOPTS[@]}" "$TGT" "cd ${DEST} && \
    for f in *.sh tests/*.sh remote/*.sh; do [ -f \"\$f\" ] && sed -i 's/\r\$//' \"\$f\"; done; \
    chmod +x *.sh tests/*.sh remote/*.sh 2>/dev/null; true"
grn "    done"

echo "==> verifying syntax on the box"
if ssh "${SSHOPTS[@]}" "$TGT" "cd ${DEST} && for f in *.sh; do bash -n \$f || exit 1; done"; then
    grn "    all scripts parse"
else
    red "    syntax errors on the remote box"; exit 1
fi

echo "==> running harness self-tests"
ssh "${SSHOPTS[@]}" "$TGT" "cd ${DEST} && bash tests/test_guard.sh && bash tests/test_report.sh" \
    && grn "    self-tests pass" || { red "    self-tests FAILED"; exit 1; }

echo "==> checking prerequisites"
ssh "${SSHOPTS[@]}" "$TGT" 'bash -s' <<'EOS'
miss=0
for c in gcc make tmux numactl awk; do
    command -v $c >/dev/null 2>&1 || { echo "  MISSING: $c"; miss=1; }
done
[ -x /opt/mext/bin/mext_status.sh ] || echo "  note: /opt/mext/bin/mext_status.sh not found (MEXT not installed?)"
[ -x /opt/mext/bin/limit_memory.sh ] || echo "  note: /opt/mext/bin/limit_memory.sh not found (needed for mode changes)"
sudo -n true 2>/dev/null && echo "  passwordless sudo: yes" || echo "  passwordless sudo: NO (campaign reboots will block)"
[ $miss -eq 0 ] && echo "  core tools: ok"
EOS

echo "==> preflight snapshot"
ssh "${SSHOPTS[@]}" "$TGT" "cd ${DEST} && ./01_preflight.sh" || yel "  preflight reported FAILs - resolve before running a campaign"

cat <<EOF

$(grn "Harness installed at ${DEST} on ${HOST}")

Next:
  ./remote/run_campaign.sh --host ${HOST} --user ${USER}${KEY:+ --key ${KEY}} --dry-run
EOF
