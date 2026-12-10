#!/bin/bash
# Network stage (DC-facing): per-HCA RDMA loopback bandwidth (ib_write_bw)
# plus iperf3 throughput to the scraper box.
#
# Env:
#   IB_EXPECTED        "true"/"false" (default true): require InfiniBand HCAs
#   IB_MIN_PORT_GBITS  required when IB_EXPECTED=true: minimum per-port
#                      loopback bandwidth in Gbits/s
#   SCRAPER_IP         required: iperf3 server host (runbook starts it)
#   IPERF3_MIN_GBPS    required: minimum iperf3 throughput in Gbps
#   PUSHGATEWAY_URL    optional pushgateway endpoint (per-HCA ib_port_gbits,
#                       net_gbps pushed)
#   BURNIN_DIR         base dir (default /var/log/compute-tests); records.jsonl
#                      is written under $BURNIN_DIR/results
#   BURNIN_HCA_LIST    optional override for the HCA list (newline-separated
#                       HCA names); production default is the contents of
#                       /sys/class/infiniband. For test stubbing only.
#
# Exits non-zero on any failure; the runner uses failed_when: false and reads records.
set -uo pipefail

# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status net starting

IB_EXPECTED="${IB_EXPECTED:-true}"
SCRAPER_IP="${SCRAPER_IP:-}"
IPERF3_MIN_GBPS="${IPERF3_MIN_GBPS:-}"
if [ -z "$SCRAPER_IP" ]; then
    record 1 net iperf3 skip "" ">= ${IPERF3_MIN_GBPS:-?} Gbps" \
        "SCRAPER_IP not set — iperf3 throughput check skipped"
fi
if [ "$IB_EXPECTED" = "true" ]; then
    IB_MIN_PORT_GBITS="${IB_MIN_PORT_GBITS:?IB_MIN_PORT_GBITS is required when IB_EXPECTED=true}"
else
    IB_MIN_PORT_GBITS="${IB_MIN_PORT_GBITS:-}"
fi
FAIL=0

if [ -n "${BURNIN_HCA_LIST:-}" ]; then
    HCAS="$BURNIN_HCA_LIST"
else
    HCAS="$(ls /sys/class/infiniband 2>/dev/null || true)"
fi

run_ib_loopback() {
    # $1 = HCA name; echoes BW average in Gbits/s (empty on failure).
    local h="$1"
    ib_write_bw -d "$h" --report_gbits -D 10 >"$BURNIN_DIR/ib-$h-server.log" 2>&1 &
    local svr=$!
    sleep 1
    ib_write_bw -d "$h" --report_gbits -D 3 127.0.0.1 \
        >"$BURNIN_DIR/ib-$h-client.log" 2>&1
    local cli_rc=$?
    kill "$svr" 2>/dev/null || true
    ( sleep 5; kill -9 "$svr" 2>/dev/null ) &
    # The server is SIGTERMed after the client finishes, so its exit status is
    # meaningless (128+15); only the client result matters.
    if [ "$cli_rc" -ne 0 ]; then
        echo "ib_write_bw loopback on $h failed (client rc=$cli_rc)" >&2
        return 1
    fi
    #   65536     5000           0.00             298.54  	   0.456789
    # Take the LAST data line's BW average (column 4); rows are keyed on a
    # numeric #bytes field so the trailing --- separator line is skipped.
    awk '/BW average/ {header=1; next} header && NF && $1 ~ /^[0-9]+$/ {val=$4} END {print val}' \
        "$BURNIN_DIR/ib-$h-client.log"
}

if [ -z "$HCAS" ]; then
    if [ "$IB_EXPECTED" = "true" ]; then
        record 1 net hca_present fail "0" ">= 1" "no InfiniBand HCAs found"
        FAIL=1
    elif [ "${BURNIN_STRICT:-false}" = "true" ]; then
        record 1 net hca_present fail "0" ">= 1" "no HCAs and ib_expected=false — skipped required test blocks sign-off"
        FAIL=1
    else
        record 1 net hca_present skip "" "" "no HCAs (ib_expected=false)"
    fi
else
    if [ "$IB_EXPECTED" != "true" ]; then
        if [ "${BURNIN_STRICT:-false}" = "true" ]; then
            record 1 net hca_present fail "$(echo "$HCAS" | wc -l | tr -d ' ')" ">= 1" "HCAs present but ib_expected=false — skipped required test blocks sign-off"
            FAIL=1
        else
            record 1 net hca_present skip "" "" "HCAs present but ib_expected=false"
        fi
    fi
    if [ "$IB_EXPECTED" = "true" ]; then
    for h in $HCAS; do
        if ! BW="$(run_ib_loopback "$h")"; then
            record 1 net "$h/ib_port" fail "" ">= ${IB_MIN_PORT_GBITS} Gbits/s" "$h loopback test failed"
            FAIL=1
            continue
        fi
        if [[ "$BW" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
            push_metric "/netloop/$h" "ib_port_gbits{hca=\"$h\",run=\"$RUN_ID\"} $BW"
            if awk "BEGIN {exit !($BW >= $IB_MIN_PORT_GBITS)}"; then
                record 1 net "$h/ib_port" pass "$BW Gbits/s" ">= ${IB_MIN_PORT_GBITS} Gbits/s" "$h"
            else
                record 1 net "$h/ib_port" fail "$BW Gbits/s" ">= ${IB_MIN_PORT_GBITS} Gbits/s" "$h"
                FAIL=1
            fi
        else
            record 1 net "$h/ib_port" fail "" ">= ${IB_MIN_PORT_GBITS} Gbits/s" "$h unparseable bandwidth${BW:+: $BW}"
            FAIL=1
        fi
    done
    fi
fi

# iperf3 to the scraper box (30s) — only when a collector is configured.
if [ -n "$SCRAPER_IP" ]; then
    IPERF_OUT="$(iperf3 -c "$SCRAPER_IP" -t 30 -J 2>"$BURNIN_DIR/iperf3.err")"
    IPERF_RC=$?
    if [ "$IPERF_RC" -ne 0 ]; then
        record 1 net iperf3 fail "" ">= ${IPERF3_MIN_GBPS} Gbps" "iperf3 to $SCRAPER_IP failed rc=$IPERF_RC: $(head -n 1 "$BURNIN_DIR/iperf3.err" 2>/dev/null)"
        FAIL=1
    elif ! GBPS="$(jq -r 'try (.end.sum_received.bits_per_second / 1e9 | tostring) // empty' <<<"$IPERF_OUT" 2>/dev/null)" \
        || [ -z "$GBPS" ]; then
        record 1 net iperf3 fail "" ">= ${IPERF3_MIN_GBPS} Gbps" "unparseable iperf3 result"
        FAIL=1
    else
        GBPS="$(awk "BEGIN {printf \"%.3f\", $GBPS}")"
        push_metric "/metric/net_gbps" "net_gbps{run=\"$RUN_ID\"} $GBPS"
        if awk "BEGIN {exit !($GBPS >= $IPERF3_MIN_GBPS)}"; then
            record 1 net iperf3 pass "$GBPS Gbps" ">= ${IPERF3_MIN_GBPS} Gbps" "to $SCRAPER_IP"
        else
            record 1 net iperf3 fail "$GBPS Gbps" ">= ${IPERF3_MIN_GBPS} Gbps" "to $SCRAPER_IP"
            FAIL=1
        fi
    fi
fi

if [ "$FAIL" -eq 0 ]; then
    stage_status net passed
else
    stage_status net failed
fi
exit "$FAIL"
