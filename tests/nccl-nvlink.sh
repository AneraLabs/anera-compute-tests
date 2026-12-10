#!/bin/bash
# Stage nccl: NVLink fabric health + NCCL all_reduce_perf across all GPUs
# (DC-facing interconnect test).
#
# Env:
#   NVLINK_EXPECTED_LINKS  required; number of NVLink links expected up
#   NCCL_MIN_BUSBW_GBS     required; minimum acceptable busbw (GB/s)
#   PUSHGATEWAY_URL        optional; metrics pushgateway endpoint
#   BURNIN_DIR             optional; results dir override (default /var/log/compute-tests)
#
# Task 10's build step provides the binary at
# /opt/compute-tests/nccl-tests/build/all_reduce_perf.
set -uo pipefail
# shellcheck disable=SC1091 source=lib.sh
# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status nccl starting

[ -n "${NVLINK_EXPECTED_LINKS:-}" ] || { echo "NVLINK_EXPECTED_LINKS not set" >&2; stage_status nccl failed; exit 1; }
[ -n "${NCCL_MIN_BUSBW_GBS:-}" ] || { echo "NCCL_MIN_BUSBW_GBS not set" >&2; stage_status nccl failed; exit 1; }

FAIL=0

# --- fabricmanager: record but do not stop; nvlink info may still be readable
if systemctl is-active --quiet nvidia-fabricmanager; then
    record 1 nccl fabricmanager pass "active" "active"
else
    record 1 nccl fabricmanager fail "inactive" "active"
    FAIL=1
fi

# --- NVLink link count
LINKS=$(nvidia-smi nvlink -s 2>/dev/null |
    grep -cE '^[[:space:]]*Link [0-9]+( - [0-9]+)?: [0-9.]+ (GB/s|MB/s)') || LINKS=0
LINKS=${LINKS//[^0-9]/}
if [ "$LINKS" -eq "$NVLINK_EXPECTED_LINKS" ]; then
    record 1 nccl nvlink_links pass "$LINKS" "$NVLINK_EXPECTED_LINKS"
else
    record 1 nccl nvlink_links fail "$LINKS" "$NVLINK_EXPECTED_LINKS" \
        "expected $NVLINK_EXPECTED_LINKS NVLink links up"
    FAIL=1
fi
push_metric "/metric/nvlink_links" "nvlink_links $LINKS"
# Per-GPU NVLink error counters for the g5 gate (before/after delta).
NVL_ERR="{"
for idx in $(nvidia-smi --query-gpu=index --format=csv,noheader 2>/dev/null); do
    E=$(nvidia-smi -i "$idx" nvlink -e 2>/dev/null | grep -cE 'Errors [1-9]|Errors: [1-9]') || E=0
    NVL_ERR="${NVL_ERR}\"${idx}\":${E},"
    push_metric "/gpu/$idx" "nvlink_errors{gpu=\"$idx\",slot=\"pre\",run=\"$RUN_ID\"} $E"
done
NVL_ERR="${NVL_ERR%,}"
printf '{"slot":"pre","nvlink_errors":%s}\n' "$NVL_ERR" \
    > "$RESULTS_DIR/telemetry-nvlink-pre.json"

# --- NCCL all_reduce_perf
PERF=/opt/compute-tests/nccl-tests/build/all_reduce_perf
if [ ! -x "$PERF" ]; then
    record 1 nccl all_reduce fail "" "" "nccl-tests not built"
    stage_status nccl failed
    exit 1
fi

GPU_COUNT=$(nvidia-smi --list-gpus 2>/dev/null | wc -l | tr -d ' ')
"$PERF" -b 512M -e 8G -g "$GPU_COUNT" \
    >"$BURNIN_DIR/nccl-allreduce.log" 2>&1
PERF_RC=$?

# all_reduce_perf sweeps 512M→8G (sizes double each step) and prints a size
# table followed by footer lines such as "# Out of bounds values : 0 OK". Data
# rows are "size count type redop root time algbw busbw #wrong ..." — busbw is
# field 8 ($NF is #wrong, which is always 0 on success). Match the table
# header, then take field 8 of the 8 GiB row (size 8589934592): the floor is
# pinned to that message size, so other rows are not asserted.
BUSBW=$(awk -v want=8589934592 '
    /^#.*size.*count.*time.*algbw.*busbw/ { header=1; next }
    header && $1 == want { print $8; exit }
' "$BURNIN_DIR/nccl-allreduce.log")

if [ -z "$BUSBW" ]; then
    record 1 nccl all_reduce fail "" ">= ${NCCL_MIN_BUSBW_GBS} GB/s" \
        "no all_reduce result for 8 GiB message size"
    stage_status nccl failed
    exit 1
fi

if [ "$PERF_RC" -ne 0 ]; then
    DETAIL=$(tr '\n' ' ' <"$BURNIN_DIR/nccl-allreduce.log" | cut -c1-1000)
    record 1 nccl all_reduce fail "" "" "all_reduce_perf exited $PERF_RC: $DETAIL"
    stage_status nccl failed
    exit 1
fi

if ! [[ "$BUSBW" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    record 1 nccl all_reduce fail "" "" "unparseable busbw"
    FAIL=1
else
    push_metric "/metric/nccl_busbw_gbs" "nccl_busbw_gbs{run=\"$RUN_ID\"} $BUSBW"
    if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)' "$BUSBW" "$NCCL_MIN_BUSBW_GBS"; then
        PASS=0
    else
        PASS=1
    fi
    if [ "$PASS" -eq 0 ]; then
        record 1 nccl all_reduce pass "$BUSBW GB/s" ">= $NCCL_MIN_BUSBW_GBS GB/s"
    else
        record 1 nccl all_reduce fail "$BUSBW GB/s" ">= $NCCL_MIN_BUSBW_GBS GB/s"
        FAIL=1
    fi
fi

if [ "$FAIL" -eq 0 ]; then
    stage_status nccl passed
    exit 0
else
    stage_status nccl failed
    exit 1
fi
