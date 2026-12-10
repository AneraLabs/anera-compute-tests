#!/bin/bash
# Stage dcgm: NVIDIA DCGM level-4 diagnostics must pass. A non-zero exit or any failed test is a hardware failure.
# Env: PUSHGATEWAY_URL (optional). Writes $BURNIN_DIR/dcgm-diag.{json,log,stderr}.
#      DCGM_SLOT "pre" (default) or "post" — key suffix so pre/post-soak runs
#      both appear in the report (docs/hardware-acceptance-test.md requires
#      DCGM L3 before AND after the soak).
set -uo pipefail
# shellcheck disable=SC1091 source=lib.sh
# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status dcgm starting

SLOT="${DCGM_SLOT:-pre}"
KEY="dcgm_l4${SLOT:+_$SLOT}"
LOG="$BURNIN_DIR/dcgm-diag-$SLOT"

if ! command -v dcgmi >/dev/null 2>&1; then
    record 1 dcgm "$KEY" fail "" "" "dcgmi not installed"
    stage_status dcgm failed
    exit 1
fi

RC=0
dcgmi diag -r 4 -j \
    >"$LOG.json" 2>"$LOG.stderr" || RC=$?
cp "$LOG.json" "$LOG.log"

push_metric "/metric/dcgm_l4_rc/$SLOT" "dcgm_l4_rc{slot=\"$SLOT\",run=\"$RUN_ID\"} $RC"

FAILED=""
if [ "$RC" -eq 0 ]; then
    # dcgmi diag -j prints ONE JSON document (root key "DCGM Diagnostic",
    # "DCGM GPU Diagnostic" on 3.3.x); per-test statuses live under
    # .test_categories[].tests[].results[].status. Count non-Pass results;
    # unknown shape, unparseable or empty output counts as failed (fail-closed).
    if [ -s "$LOG.json" ]; then
        FAILED=$(jq -e 'if has("DCGM Diagnostic") or has("DCGM GPU Diagnostic")
            then [(.["DCGM Diagnostic"] // .["DCGM GPU Diagnostic"]).test_categories[]?.tests[]?.results[]?.status
                  // empty | select(. != "Pass")] | length
            else "unknown" end' \
            "$LOG.json" 2>/dev/null) || FAILED=""
    fi
    case "$FAILED" in
        ''|*[!0-9]*) FAILED="unknown" ;;
    esac
    if [ "$FAILED" != "0" ]; then
        record 1 dcgm "$KEY" fail "$FAILED tests failed" "0 failed" \
            "dcgmi rc=$RC, see $LOG.json"
        stage_status dcgm failed
        exit 1
    fi
    record 1 dcgm "$KEY" pass "rc=0, 0 failed" "rc=0, 0 failed"
# Per-GPU ECC telemetry for the g3 gate (before/after delta).
TELEMETRY="{"
for idx in $(nvidia-smi --query-gpu=index --format=csv,noheader 2>/dev/null); do
    E_UNC=$(nvidia-smi -i "$idx" --query-gpu=ecc.errors.uncorrected.volatile.total \
        --format=csv,noheader,nounits 2>/dev/null | tr -d ' ') ; E_UNC=${E_UNC:-0}
    E_COR=$(nvidia-smi -i "$idx" --query-gpu=ecc.errors.corrected.volatile.total \
        --format=csv,noheader,nounits 2>/dev/null | tr -d ' ') ; E_COR=${E_COR:-0}
    ROWS=$(nvidia-smi -i "$idx" --query-gpu=remapped_rows \
        --format=csv,noheader,nounits 2>/dev/null | tr -d ' ') ; ROWS=${ROWS:-n/a}
    TEMP=$(nvidia-smi -i "$idx" --query-gpu=temperature.gpu \
        --format=csv,noheader,nounits 2>/dev/null | tr -d ' ') ; TEMP=${TEMP:-n/a}
    SLOW=$(nvidia-smi -i "$idx" -q -d TEMPERATURE 2>/dev/null \
        | awk '/GPU Slowdown Temp/ {print $NF}' | tr -d 'C' | tr -d ' ')
    SLOW=${SLOW:-n/a}
    THROTTLE=$(nvidia-smi -i "$idx" --query-gpu=clocks_event_reasons.active \
        --format=csv,noheader 2>/dev/null | grep -ci "thermal" || true)
    THROTTLE=${THROTTLE:-0}
    TELEMETRY="${TELEMETRY}\"${idx}\":{\"uncorrected\":${E_UNC},\"corrected\":${E_COR},\"remapped_rows\":\"${ROWS}\",\"temp_c\":${TEMP},\"slowdown_temp_c\":${SLOW},\"thermal_throttle\":${THROTTLE}},"
    push_metric "/gpu/$idx" "gpu_temp_c{gpu=\"$idx\",slot=\"$SLOT\",run=\"$RUN_ID\"} $TEMP"
    push_metric "/gpu/$idx" "gpu_ecc_uncorrectable{gpu=\"$idx\",slot=\"$SLOT\",run=\"$RUN_ID\"} $E_UNC"
    push_metric "/gpu/$idx" "gpu_ecc_correctable{gpu=\"$idx\",slot=\"$SLOT\",run=\"$RUN_ID\"} $E_COR"
done
TELEMETRY="${TELEMETRY%,}}"
mkdir -p "$RESULTS_DIR"
printf '{"slot":"%s","gpu_ecc":%s}\n' "$SLOT" "$TELEMETRY" \
    > "$RESULTS_DIR/telemetry-dcgm-$SLOT.json"
    stage_status dcgm passed
    exit 0
fi

record 1 dcgm "$KEY" fail "$RC" "0" "dcgmi diag -r 4 exited $RC, see $LOG.json"
stage_status dcgm failed
exit 1
