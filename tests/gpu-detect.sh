#!/bin/bash
# Stage gpu-detect: GPU count, per-GPU memory, MIG-mode preflight, and the
# per-GPU inventory needed by the evidence pack.
#
# Env:
#   GPU_EXPECTED_COUNT     required; number of GPUs
#   GPU_MIN_MEMORY_MIB     required; allocatable memory floor per GPU
#   GPU_MIG_REQUIRED       "disabled" (default) — MIG mode must be off; any
#                          other value is treated as an unsupported config.
#   BURNIN_STRICT          "true" → skips become fails (acceptance doc)
#   PUSHGATEWAY_URL        optional
set -uo pipefail
# shellcheck disable=SC1091 source=lib.sh
# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status gpu-detect starting

EXPECTED_COUNT="${GPU_EXPECTED_COUNT:?GPU_EXPECTED_COUNT required}"
MIN_MIB="${GPU_MIN_MEMORY_MIB:?GPU_MIN_MEMORY_MIB required}"
MIG_REQUIRED="${GPU_MIG_REQUIRED:-disabled}"

OUT=$(nvidia-smi --query-gpu=index,name,memory.total,uuid --format=csv,noheader,nounits 2>&1) || {
    record 1 gpu-detect nvidia_smi fail "" "" "nvidia-smi failed: ${OUT//$'\n'/ }"
    stage_status gpu-detect failed
    exit 1
}

COUNT=$(echo "$OUT" | grep -c .)
if [ "$COUNT" -eq "$EXPECTED_COUNT" ]; then
    record 1 gpu-detect gpu_count pass "$COUNT" "$EXPECTED_COUNT"
else
    record 1 gpu-detect gpu_count fail "$COUNT" "$EXPECTED_COUNT"
fi
push_metric "/metric/gpu_count" "gpu_count{run=\"$RUN_ID\"} $COUNT"

FAIL=0
while IFS=, read -r idx name mem uuid; do
    idx=$(echo "$idx" | tr -d ' ')
    mem=$(echo "$mem" | tr -d ' ')
    uuid=$(echo "$uuid" | tr -d ' ')
    push_metric "/gpu/$idx" "gpu_mem_mib{gpu=\"$idx\",run=\"$RUN_ID\"} $mem"
    case "$mem" in
        ''|*[!0-9]*)
            record 1 gpu-detect "gpu$idx/mem" fail "$mem" ">= $MIN_MIB" "gpu $idx ($name): unparseable memory value"
            FAIL=1
            continue;;
    esac
    if [ "$mem" -lt "$MIN_MIB" ]; then
        record 1 gpu-detect "gpu$idx/mem" fail "$mem" ">= $MIN_MIB" "gpu $idx ($name)"
        FAIL=1
    fi
    # MIG mode: `nvidia-smi -L` per the acceptance doc (a bare -L line check is
    # insufficient — MIG mode is per-GPU and `-L` prints MIG devices only when
    # enabled; absence of MIG device lines = MIG off for that GPU).
    MIG_LINES=$(nvidia-smi -L -i "$idx" 2>/dev/null | grep -c "MIG " || true)
    if [ "$MIG_REQUIRED" = "disabled" ]; then
        if [ "$MIG_LINES" -gt 0 ]; then
            record 1 gpu-detect "gpu$idx/mig" fail "enabled ($MIG_LINES devices)" "disabled" "gpu $idx has MIG instances; required disabled"
            FAIL=1
        else
            record 1 gpu-detect "gpu$idx/mig" pass "disabled" "disabled"
        fi
    else
        if [ "${BURNIN_STRICT:-false}" = "true" ]; then
            record 1 gpu-detect "gpu$idx/mig" fail "$MIG_REQUIRED" "unsupported" "unsupported MIG requirement"
            FAIL=1
        else
            record 1 gpu-detect "gpu$idx/mig" skip "" "" "unsupported MIG requirement"
        fi
    fi
done <<< "$OUT"

COUNT_FAIL=$([ "$COUNT" -eq "$EXPECTED_COUNT" ] && echo 0 || echo 1)
if [ "$FAIL" -eq 0 ] && [ "$COUNT_FAIL" -eq 0 ]; then
    record 1 gpu-detect gpu_mem pass "all >= $MIN_MIB" "$MIN_MIB"
    stage_status gpu-detect passed
else
    stage_status gpu-detect failed
fi
[ "$FAIL" -eq 0 ] && [ "$COUNT_FAIL" -eq 0 ]
