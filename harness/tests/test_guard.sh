#!/usr/bin/env bash
#
# test_guard.sh — self-test for the arm guard in _lib.sh.
#
# The guard is the safety mechanism that makes "we changed exactly one variable"
# auditable instead of merely asserted. If it silently allows a mismatched box,
# every number in the evaluation is unsound. These cases lock in the failures
# that were found in the original inline implementation:
#   * a Memory-Doubling box being accepted as the "mext5050" arm
#   * "1.5 TB" of MEXT memory parsing as 1 and passing the baseline guard
#   * an empty MEXT_GB short-circuiting the baseline check entirely
#
# Runs anywhere (no MEXT, no root). Usage:  ./tests/test_guard.sh

set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="${HERE}//../_lib.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0

mk_status() { # mk_status <dram-str> <mext-str>
    cat > "$TMP/status.sh" <<EOF
#!/usr/bin/env bash
echo "Memory from DRAM: $1"
echo "MEXT Predictive Memory: $2"
EOF
    chmod +x "$TMP/status.sh"
}

# check <desc> <arm> <ALLOW|REFUSE> <capped yes|no> <mextd yes|no> <dram-str> <mext-str>
check() {
    local desc="$1" arm="$2" want="$3" capped="$4" mextd="$5" dram="$6" mext="$7"
    mk_status "$dram" "$mext"

    local out rc got
    out=$(
        set -uo pipefail
        MEXT_STATUS="$TMP/status.sh" NATIVE_DRAM_GB=755 OUTDIR="$TMP/out"
        export MEXT_STATUS NATIVE_DRAM_GB OUTDIR
        # shellcheck source=../_lib.sh
        source "$LIB"
        # Inject the detected state directly: this unit-tests the guard's decision
        # logic, not free(1)/systemctl(1) probing.
        DRAM_GB="$(status_gb 'Memory from DRAM')"
        MEXT_GB="$(status_gb 'MEXT Predictive Memory')"
        DRAM_CAPPED="$capped"
        MEXTD_ACTIVE="$mextd"
        TOTAL_GB=772
        guard_arm "$arm" 2>&1
    ) && rc=0 || rc=1
    # 2>&1 must be INSIDE the substitution; outside it redirects the assignment
    # and the guard's refusal messages leak to the terminal.

    [ "$rc" -eq 0 ] && got="ALLOW" || got="REFUSE"
    if [ "$got" = "$want" ]; then
        printf '  \033[32mPASS\033[0m %-50s -> %s\n' "$desc" "$got"; PASS=$((PASS+1))
    else
        printf '  \033[31mFAIL\033[0m %-50s -> %s (wanted %s)\n' "$desc" "$got" "$want"; FAIL=$((FAIL+1))
        echo "$out" | sed 's/^/         /' | head -4
    fi
}

echo "guard_arm decision table"
#      description                                  arm       want    capped mextd dram      mext
check "50/50: capped, mextd on, 383/389"            mext5050  ALLOW   yes    yes   "383 GB"  "389 GB"
check "Memory-Doubling mislabeled as 50/50"         mext5050  REFUSE  no     yes   "755 GB"  "761 GB"
check "50/50 but DRAM not actually halved"          mext5050  REFUSE  yes    yes   "740 GB"  "761 GB"
check "50/50 but mextd inactive"                    mext5050  REFUSE  yes    no    "383 GB"  "389 GB"
check "50/50 but split is 4:1, not 50/50"           mext5050  REFUSE  yes    yes   "189 GB"  "900 GB"
check "baseline: uncapped, mextd off, no MEXT"      baseline  ALLOW   no     no    "755 GB"  "0 GB"
check "baseline but DRAM still capped"              baseline  REFUSE  yes    no    "383 GB"  "0 GB"
check "baseline but MEXT memory still mapped"       baseline  REFUSE  no     no    "755 GB"  "761 GB"
check "baseline, MEXT reports TB (old bug: read 1)" baseline  REFUSE  no     no    "755 GB"  "1.5 TB"
check "unknown arm name"                            bogus     REFUSE  no     no    "755 GB"  "0 GB"

echo
echo "status_gb unit conversion"
unit_case() { # <input> <expect-gb>
    mk_status "$1" "0 GB"
    local got
    got=$( MEXT_STATUS="$TMP/status.sh"; export MEXT_STATUS
           source "$LIB"; status_gb 'Memory from DRAM' )
    if [ "${got:-}" = "$2" ]; then
        printf '  \033[32mPASS\033[0m %-20s -> %s GB\n' "$1" "$got"; PASS=$((PASS+1))
    else
        printf '  \033[31mFAIL\033[0m %-20s -> %s GB (wanted %s)\n' "$1" "${got:-<empty>}" "$2"; FAIL=$((FAIL+1))
    fi
}
unit_case "383 GB" 383
unit_case "1.5 TB" 1536      # old gsub+int() form returned 1
unit_case "2 TB"   2048
unit_case "512 MB" 1         # rounds, does not truncate to 0

echo
echo "detect_mode under set -e"
# Regression: detect_mode ended with `grep -q memmap= /proc/cmdline`, which exits
# 1 on an UNCAPPED (baseline) box. As the last command in the function that
# became its return value, so `set -e` killed the caller before it ran anything —
# silently, with no error. Every baseline arm died at startup.
mk_status "755 GB" "0 GB"
if ( set -euo pipefail
     MEXT_STATUS="$TMP/status.sh"; export MEXT_STATUS
     source "$LIB"
     # simulate an uncapped box regardless of this machine's real cmdline
     grep() { return 1; }
     detect_mode
     echo reached ) >/dev/null 2>&1; then
    printf '  \033[32mPASS\033[0m %s\n' "detect_mode returns 0 on an uncapped box"; PASS=$((PASS+1))
else
    printf '  \033[31mFAIL\033[0m %s\n' "detect_mode returns 0 on an uncapped box (set -e would kill the run)"; FAIL=$((FAIL+1))
fi

echo
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
