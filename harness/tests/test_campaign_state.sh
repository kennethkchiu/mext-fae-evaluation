#!/usr/bin/env bash
#
# test_campaign_state.sh — verify the campaign driver's resume logic.
#
# run_campaign.sh must survive the reboots it causes. If the state machine is
# wrong, an interrupted campaign either restarts from scratch (wasting an hour
# and a reboot cycle) or skips an arm that never actually ran (silently
# producing an incomplete comparison). Neither failure is visible at the time.
#
# This exercises the state get/set/skip logic against a LOCAL fake "remote",
# so it needs no lab box. Usage:  ./tests/test_campaign_state.sh

set -uo pipefail
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){  printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad(){ printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }

# Mirror the driver's state primitives, with rsh redirected to local shell.
STATE="$TMP/state"
rsh() { bash -c "$*"; }
state_get()  { rsh "grep -E '^$1=' $STATE 2>/dev/null | tail -1 | cut -d= -f2" 2>/dev/null; }
state_set()  { rsh "touch $STATE; sed -i '/^$1=/d' $STATE 2>/dev/null; echo '$1=$2' >> $STATE"; }

echo "campaign state machine"

# empty state -> nothing is done
[ -z "$(state_get arm_baseline)" ] && ok "unset key reads empty" || bad "unset key reads empty"

# set then read
state_set arm_baseline done
[ "$(state_get arm_baseline)" = "done" ] && ok "set/get round-trips" || bad "set/get round-trips"

# overwrite must REPLACE, not append a second line (or the tail -1 would mask a
# stale value and a re-run could read the wrong status)
state_set arm_baseline running
state_set arm_baseline done
n=$(grep -c '^arm_baseline=' "$STATE")
[ "$n" = "1" ] && ok "overwrite replaces (1 line, not $n)" || bad "overwrite replaces (got $n lines)"

# independent keys do not collide
state_set arm_mext5050 done
state_set mode_mext5050 set
[ "$(state_get arm_baseline)" = "done" ] && [ "$(state_get mode_mext5050)" = "set" ] \
  && ok "keys are independent" || bad "keys are independent"

# a key that is a prefix of another must not match it
state_set arm_mext5050_extra weird
[ "$(state_get arm_mext5050)" = "done" ] && ok "prefix keys do not alias" || bad "prefix keys do not alias"

# --- resume simulation: 3 arms, interrupted after the 2nd ------------------
echo
echo "resume after interruption"
rm -f "$STATE"
ARMS=(baseline mext5050 halfdram-nomext)
RAN=()
simulate() {   # $1 = stop_after (0 = run all)
    local stop="$1" count=0
    for a in "${ARMS[@]}"; do
        if [ "$(state_get "arm_${a}")" = "done" ]; then continue; fi
        RAN+=("$a")
        state_set "arm_${a}" done
        count=$((count+1))
        [ "$stop" -gt 0 ] && [ "$count" -ge "$stop" ] && return 0
    done
}
RAN=(); simulate 2
[ "${RAN[*]}" = "baseline mext5050" ] && ok "first pass runs arms 1-2" || bad "first pass runs arms 1-2 (got: ${RAN[*]})"

RAN=(); simulate 0
[ "${RAN[*]}" = "halfdram-nomext" ] \
  && ok "resume runs ONLY the remaining arm" \
  || bad "resume runs ONLY the remaining arm (got: ${RAN[*]})"

RAN=(); simulate 0
[ "${#RAN[@]}" = "0" ] && ok "re-run of a complete campaign is a no-op" || bad "re-run of a complete campaign is a no-op (ran: ${RAN[*]})"

# --reset clears everything
rm -f "$STATE"
[ -z "$(state_get arm_baseline)" ] && ok "reset clears state" || bad "reset clears state"

# --- mode/arm are tracked separately so a reboot mid-arm resumes correctly ---
echo
echo "mode vs arm tracking"
rm -f "$STATE"
state_set mode_mext5050 set          # mode applied + rebooted, workload not yet run
[ "$(state_get mode_mext5050)" = "set" ] && [ -z "$(state_get arm_mext5050)" ] \
  && ok "mode-set-but-arm-unrun is representable" \
  || bad "mode-set-but-arm-unrun is representable"
# In that state the driver must SKIP the reboot but still RUN the workload.
skip_reboot=$([ "$(state_get mode_mext5050)" = "set" ] && echo yes || echo no)
run_wl=$([ "$(state_get arm_mext5050)" != "done" ] && echo yes || echo no)
[ "$skip_reboot" = yes ] && [ "$run_wl" = yes ] \
  && ok "resume skips the reboot, still runs the workload" \
  || bad "resume skips the reboot, still runs the workload"

echo
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
