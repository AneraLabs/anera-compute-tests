#!/bin/bash
# Shared burn-in helpers: JSON result records + Pushgateway pushes.
# Sourced by every stage script. Env: PUSHGATEWAY_URL (optional),
# BURNIN_RUN_ID (per-play run id — every push lands in a /run/<id> group so
# the dashboard can select one run instead of mixing all history).
BURNIN_DIR="${BURNIN_DIR:-/var/log/compute-tests}"
RESULTS_DIR="$BURNIN_DIR/results"
INSTANCE=$(hostname -s)
RUN_ID="${BURNIN_RUN_ID:-adhoc}"
mkdir -p "$RESULTS_DIR"

# record <phase> <stage> <test> <status> <measured> <threshold> [detail]
# Raw-output convention: stages whose full output matters beyond the record
# values write $RESULTS_DIR/raw-<stage>.txt (fetched and embedded in the
# evidence pack by evidence.py).
record() {
    local phase="$1" stage="$2" test_name="$3" status="$4"
    local measured="$5" threshold="$6" detail="${7:-}"
    jq -n -c --arg phase "$phase" --arg stage "$stage" --arg test "$test_name" \
        --arg status "$status" --arg measured "$measured" \
        --arg threshold "$threshold" --arg detail "$detail" \
        '{phase:$phase,stage:$stage,test:$test,status:$status,measured:$measured,threshold:$threshold,detail:$detail}' \
        >> "$RESULTS_DIR/records.jsonl" || echo "record: append failed for $stage/$test_name" >&2
}

# push_metric <url_suffix_labels> <body_line>
push_metric() {
    [ -n "${PUSHGATEWAY_URL:-}" ] || return 0
    # The exposition format requires a final newline; a body without one is
    # rejected with "unexpected end of input stream" (HTTP 400).
    # The /run/<id> component is part of the grouping key: pushes from
    # different runs never replace each other's groups.
    curl -sSf --max-time 10 -X PUT --data-binary "$2"$'\n' \
        "${PUSHGATEWAY_URL}/metrics/job/burnin/instance/${INSTANCE}/run/${RUN_ID}${1}" \
        || echo "push failed: $2" >&2
}

# stage_status <stage> <starting|passed|failed>
# Pushes burnin_stage_result{stage,status}=1 (legacy/timeline) AND
# burnin_stage_state{stage}=1|2|3 (passed|starting|failed) — the state gauge
# is a single series per stage+run whose every push REPLACES the previous
# value, so "latest sample in range" is always the true current state
# (max_over_time per status showed RUN and PASS simultaneously).
stage_status() {
    local stage="$1" state="$2" code=1
    [ "$state" = "starting" ] && code=2
    [ "$state" = "failed" ] && code=3
    # /stage/<name> and /st/<name> become label pairs stage="..." / st="..."
    # on the stored series; st="..." is noise but harmless (dashboard queries
    # select on stage/run only).
    push_metric "/stage/$1" "burnin_stage_result{stage=\"$1\",status=\"$2\"} 1"
    push_metric "/st/$1" "burnin_stage_state{stage=\"$1\",run=\"$RUN_ID\"} $code"
}
