#!/bin/bash
# Stage system: bare-metal confirmation + boot kernel log scan.
# Draft Hardware.md checks #1 (bare metal) and #7 (kernel part: GPU Xid,
# uncorrectable PCIe AER, machine check, thermal trip — "from boot to the
# end of the run" = whole current boot via journalctl -k -b).
# Env: BURNIN_STRICT (skip→fail when true), PUSHGATEWAY_URL, BURNIN_RUN_ID
set -uo pipefail
# shellcheck disable=SC1091 source=lib.sh
# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status system starting

FAIL=0

# 1. Bare metal: systemd-detect-virt must print none/empty; CPU flags must
#    not include hypervisor.
VIRT="$(systemd-detect-virt 2>/dev/null || true)"
if [ -z "$VIRT" ] || [ "$VIRT" = "none" ]; then
    if grep -qi 'hypervisor' /proc/cpuinfo 2>/dev/null; then
        record 1 system bare_metal fail "cpu flag hypervisor" "none" \
            "CPU flags report hypervisor despite systemd-detect-virt=none"
        FAIL=1
    else
        record 1 system bare_metal pass "bare metal" "none"
    fi
else
    record 1 system bare_metal fail "$VIRT" "none" \
        "systemd-detect-virt reports a hypervisor"
    FAIL=1
fi

# 2. Kernel log scan (whole boot). Correctable AER lines are normal noise;
#    the draft fails on uncorrectable ones.
PATTERNS='NVRM.*Xid|AER.*(Fatal|uncorrect(ed|able))|Machine check|Thermal trip'
SCAN="$(journalctl -k -b --no-pager 2>/dev/null | grep -m 20 -E "$PATTERNS")"
if [ -n "$SCAN" ]; then
    N=$(wc -l <<<"$SCAN")
    record 1 system kernel_log fail "$N hits" "0 hits" \
        "$(head -5 <<<"$SCAN" | tr '\n' ' ' | cut -c1-300)"
    FAIL=1
else
    record 1 system kernel_log pass "0 hits" "0 hits" "boot log clean"
fi

# Raw output capture: the scan hits (or a clean note) for the evidence pack.
printf '%s\n' "${SCAN:-boot log clean — no Xid/AER/MCE/thermal-trip lines}" \
    > "$RESULTS_DIR/raw-system.txt"

# 3. Push gauges.
push_metric "/metric/system_checks" "system_bare_metal{run=\"$RUN_ID\"} $([ "$FAIL" -eq 0 ] && echo 1 || echo 0)"

if [ "$FAIL" -eq 0 ]; then
    stage_status system passed
else
    stage_status system failed
fi
[ "$FAIL" -eq 0 ]
