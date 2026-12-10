#!/bin/bash
# IB port-state check (docs/hardware-acceptance-test.md "Every declared
# InfiniBand HCA/port is present, Active/LinkUp at the specified speed and
# width"). Complements net-check.sh's loopback *bandwidth* measurement: this
# one verifies every HCA/port's state, rate and width via ibstat.
#
# Env:
#   IB_EXPECTED       "true"/"false" (default true): fail when no HCAs found
#   IB_EXPECTED_PORTS required when IB_EXPECTED=true: declared port count
#   IB_RATED_SPEED_GBITS  required when IB_EXPECTED=true: rated port speed
#   IB_RATED_WIDTH    required when IB_EXPECTED=true: rated width (e.g. "8x")
#   BURNIN_STRICT     "true" → skips become fails
#   BURNIN_DIR, PUSHGATEWAY_URL
set -uo pipefail
# shellcheck disable=SC1091 source=lib.sh
# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status ib-ports starting

IB_EXPECTED="${IB_EXPECTED:-true}"
STRICT="${BURNIN_STRICT:-false}"
FAIL=0

HCAS=$(ls /sys/class/infiniband 2>/dev/null || true)
if [ -z "$HCAS" ]; then
    if [ "$IB_EXPECTED" = "true" ] || [ "$STRICT" = "true" ]; then
        record 1 ib-ports hca_present fail "0" ">= 1" "no InfiniBand HCAs found"
        stage_status ib-ports failed
        exit 1
    fi
    record 1 ib-ports hca_present skip "" "" "no HCAs (ib_expected=false)"
    stage_status ib-ports passed
    exit 0
fi

TOTAL_PORTS=0
for h in $HCAS; do
    if ! command -v ibstat >/dev/null 2>&1; then
        record 1 ib-ports "ibstat_present" fail "" "present" "ibstat not installed (perftest/rdma-core)"
        stage_status ib-ports failed
        exit 1
    fi
    STAT=$(ibstat "$h" 2>/dev/null)
    if [ -z "$STAT" ]; then
        record 1 ib-ports "$h/state" fail "no output" "Active/LinkUp" "$h"
        FAIL=1
        continue
    fi
    # ibstat output per port block:
    #   Port 1:
    #   State:              Active
    #   Physical state:     LinkUp
    #   Rate:               400
    #   Width:              8x
    PORT_COUNT=$(echo "$STAT" | grep -cE '^[[:space:]]*Port [0-9]+:')
    TOTAL_PORTS=$((TOTAL_PORTS + PORT_COUNT))
    # Line-based parse (ibstat blocks are regular: Port line followed by
    # State/Physical state/Rate/Width lines; several ports per HCA).
    while IFS= read -r line; do
        case "$line" in
            *"Port "*:*) port=$(echo "$line" | grep -oE '[0-9]+'); state=""; phys=""; rate=""; width="";;
            *"State:"*) state=$(echo "$line" | awk '{print $2}');;
            *"Physical state:"*) phys=$(echo "$line" | awk '{print $3}');;
            *"Rate:"*) rate=$(echo "$line" | awk '{print $2}');;
            *"Width:"*) width=$(echo "$line" | awk '{print $2}');;
        esac
        # A complete port block ends at the Width line — evaluate there.
        case "$line" in
            *"Width:"*)
                [ -z "$port" ] && continue
                if [ "$state" = "Active" ] && [ "$phys" = "LinkUp" ]; then
                    record 1 ib-ports "$h/p$port/state" pass "$state/$phys" "Active/LinkUp"
                else
                    record 1 ib-ports "$h/p$port/state" fail "${state:-unknown}/${phys:-unknown}" "Active/LinkUp" "$h"
                    FAIL=1
                fi
                port_state=0
                [ "$state" = "Active" ] && port_state=1
                push_metric "/netstate/$h" "ib_port_state{hca=\"$h\",port=\"$port\",run=\"$RUN_ID\"} $port_state"
                push_metric "/netrate/$h" "ib_port_rate_gbits{hca=\"$h\",port=\"$port\",run=\"$RUN_ID\"} ${rate:-0}"
                if [ -n "${IB_RATED_SPEED_GBITS:-}" ] && [ -n "$rate" ] && [ "$rate" -lt "$IB_RATED_SPEED_GBITS" ] 2>/dev/null; then
                    record 1 ib-ports "$h/p$port/rate" fail "$rate Gbits" ">= $IB_RATED_SPEED_GBITS" "$h"
                    FAIL=1
                fi
                if [ -n "${IB_RATED_WIDTH:-}" ] && [ -n "$width" ] && [ "$width" != "$IB_RATED_WIDTH" ]; then
                    record 1 ib-ports "$h/p$port/width" fail "$width" "$IB_RATED_WIDTH" "$h"
                    FAIL=1
                fi
                ;;
        esac
    done <<< "$STAT"
done

if [ -n "${IB_EXPECTED_PORTS:-}" ] && [ "$TOTAL_PORTS" -ne "$IB_EXPECTED_PORTS" ]; then
    record 1 ib-ports port_count fail "$TOTAL_PORTS" "$IB_EXPECTED_PORTS" "declared HCA ports not all present"
    FAIL=1
fi

if [ "$FAIL" -eq 0 ]; then
    record 1 ib-ports summary pass "$TOTAL_PORTS ports checked" ""
    stage_status ib-ports passed
else
    stage_status ib-ports failed
fi
[ "$FAIL" -eq 0 ]
