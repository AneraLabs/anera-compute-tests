#!/bin/bash
# run_tests.sh — standalone on-node burn-in runner.
# Runs the node-side acceptance stages (gpu-detect, system, dcgm-diag pre/post,
# nccl-nvlink, storage(+post), net, soak + gates) exactly as the ansible
# playbook would, then renders report.md with a Reproduction section
# (framework sha + effective variables) so results are reproducible.
#
# Usage: run_tests.sh [--profile NAME] [--env FILE] [--stages LIST] [--out DIR]
#                     [--strict] [--help]
# --profile NAME sources profiles/NAME.env (e.g. devgpu, b300) after the
# built-in defaults. See tests.env.example for every variable and its default.
set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILES_DIR="$REPO_DIR/profiles"
STAGES_DEFAULT="gpu_detect,system,dcgm,nccl,storage,net,soak"
STAGES="$STAGES_DEFAULT"
ENV_FILE=""
PROFILE=""
OUT=""
STRICT=false

usage() {
    sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    echo
    echo "Profiles: $(ls "$PROFILES_DIR" 2>/dev/null | sed 's/\.env$//' | tr '\n' ' ')"
    echo "Variables: see tests.env.example (defaults match the ansible playbook)."
    echo "Precedence: environment > --env file > --profile > built-in defaults."
    echo
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --profile) PROFILE="$2"; shift 2;;
        --stages) STAGES="$2"; shift 2;;
        --out)    OUT="$2"; shift 2;;
        --strict) STRICT=true; shift;;
        --help|-h) usage;;
        *) echo "unknown flag: $1 (--help)" >&2; exit 2;;
    esac
done

# 1. Defaults (tests.env.example doubles as documentation and fallback) —
#    applied ONLY for variables not already set in the environment, so
#    explicitly passed env (e.g. VENV_BIN=...) always wins over the example
#    file's empty placeholders.
if [ -f "$REPO_DIR/tests.env.example" ]; then
    while IFS= read -r line; do
        case "$line" in \#*|"") continue;; esac
        # Strip inline comments (" # ..." after the value); quoted values
        # containing " #" would break, so the example file avoids those.
        value="${line#*=}"
        value="${value%%[[:space:]]#*}"             # cut inline comment
        value="${value%"${value##*[![:space:]]}"}"  # trim trailing whitespace
        var="${line%%=*}"
        if [ -z "${!var+x}" ]; then
            export "$var=$value"
        fi
    done < <(grep -vE '^\s*(#|$)' "$REPO_DIR/tests.env.example")
fi
# 2. Profile: hardware-specific values (e.g. devgpu, b300) — applied after
#    the built-in defaults, before --env.
if [ -n "$PROFILE" ]; then
    [ -f "$PROFILES_DIR/$PROFILE.env" ] || { echo "unknown profile: $PROFILE" >&2; exit 2; }
    # shellcheck disable=SC1090
    set -a; source "$PROFILES_DIR/$PROFILE.env"; set +a
fi
# 3. User env file: explicit intent for this run — wins over both the
#    profile and any inherited env.
if [ -n "$ENV_FILE" ]; then
    [ -f "$ENV_FILE" ] || { echo "env file not found: $ENV_FILE" >&2; exit 2; }
    # shellcheck disable=SC1090
    set -a; source "$ENV_FILE"; set +a
fi

RUN_ID="$(date +%Y%m%dT%H%M%S)"
OUT="${OUT:-$REPO_DIR/run-$RUN_ID}"
mkdir -p "$OUT/results"
# Standalone runs keep ALL artifacts in the run dir: lib.sh (shell stages)
# derives its paths from BURNIN_DIR; the python stages read RESULTS_DIR.
export BURNIN_DIR="$OUT"
export RESULTS_DIR="$OUT/results"
export BENCH_LOG_DIR="$OUT"   # soak-harness serve log lives here too
# Serving-engine venv (VENV_BIN, e.g. /opt/venv/bin) must be on PATH for the
# soak stage to find vllm/sglang — ansible mode wires the same via
# burnin_venv_bin.
if [ -n "${VENV_BIN:-}" ] && [ -d "$VENV_BIN" ]; then
    PATH="$VENV_BIN:$PATH"
fi
export PATH
# Framework sha: the tests-repo checkout the client ran.
FRAMEWORK_SHA="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
printf '%s\n' "$FRAMEWORK_SHA" > "$OUT/results/framework.sha"
export BURNIN_RUN_ID="$RUN_ID"
BURNIN_INSTANCE="$(hostname -s)"
export BURNIN_INSTANCE

RUN_STAGES() {  # RUN_STAGES <log-prefix> <cmd...>
    local name="$1"; shift
    echo "[$RUN_ID] [$name] running: $*" >&2
    "$@"
    local rc=$?
    if [ $rc -eq 0 ]; then echo "[$RUN_ID] [$name] PASS" >&2
    else echo "[$RUN_ID] [$name] FAIL (rc=$rc)" >&2; FAILED_STAGES="$FAILED_STAGES $name"; fi
    return $rc
}
FAILED_STAGES=""

stage_enabled() { printf '%s\n' "$STAGES" | tr ',' '\n' | grep -qx "$1"; }

# Record controller-only stages as explicit skips so the report shows the
# full schedule (records go through the same records.jsonl).
SKIP_CONTROLLER_STAGE() {
    local name="$1" reason="$2"
    jq -n -c --arg phase "1" --arg stage "$name" --arg test "standalone" \
        --arg status "skip" --arg measured "" --arg threshold "" \
        --arg detail "$reason" \
        '{phase:$phase,stage:$stage,test:$test,status:$status,measured:$measured,threshold:$threshold,detail:$detail}' \
        >> "$RESULTS_DIR/records.jsonl"
    echo "[$RUN_ID] [$name] SKIP — $reason" >&2
}

command -v jq >/dev/null || { echo "jq required" >&2; exit 2; }

if stage_enabled gpu_detect; then
    (
        set -a
        # shellcheck disable=SC1091
        source "$REPO_DIR/lib/lib.sh"
        set +a
        RUN_STAGES gpu-detect "$REPO_DIR/tests/gpu-detect.sh"
    )
fi

if stage_enabled system; then
    (
        set -a
        # shellcheck disable=SC1091
        source "$REPO_DIR/lib/lib.sh"
        set +a
        RUN_STAGES system "$REPO_DIR/tests/system-check.sh"
    )
    [ -f "$RESULTS_DIR/raw-system.txt" ] && cp "$RESULTS_DIR/raw-system.txt" "$OUT/"
fi

if stage_enabled dcgm; then
    DCGM_SLOT=pre RUN_STAGES dcgm-diag-pre "$REPO_DIR/tests/dcgm-diag.sh"
fi

if stage_enabled nccl; then
    RUN_STAGES nccl-nvlink "$REPO_DIR/tests/nccl-nvlink.sh"
fi

if stage_enabled storage; then
    RUN_STAGES storage "$REPO_DIR/tests/storage-check.sh"
fi

if stage_enabled net; then
    if [ -n "${SCRAPER_IP:-}" ]; then
        RUN_STAGES net "$REPO_DIR/tests/net-check.sh"
    else
        (
            set -a
            # shellcheck disable=SC1091
            source "$REPO_DIR/lib/lib.sh"
            set +a
            # SCRAPER_IP unset → iperf3 cannot run; record a skip instead
            # of a hard failure (net-check.sh requires SCRAPER_IP).
            record 1 net iperf3 skip "" "" "SCRAPER_IP not set — iperf3 skipped"
            stage_status net skipped
            echo "[$RUN_ID] [net] SKIP — SCRAPER_IP not set" >&2
        )
    fi
fi

if stage_enabled soak; then
    # The harness reads SOAK_* names; tests.env.example documents the
    # BENCH_* equivalents (ansible's names). Map each one.
    export SOAK_MODEL="${SOAK_MODEL:-${BENCH_MODEL:-}}"
    export SOAK_HOURS="${SOAK_HOURS:-${BENCH_SOAK_HOURS:-12}}"
    export SOAK_MATRIX="${SOAK_MATRIX:-}"   # already SOAK-named in env example
    export SOAK_URL="${SOAK_URL:-http://127.0.0.1:30000}"
    RUN_STAGES soak "$REPO_DIR/tests/soak-harness.py"
fi

if stage_enabled dcgm; then
    DCGM_SLOT=post RUN_STAGES dcgm-diag-post "$REPO_DIR/tests/dcgm-diag.sh"
fi

if stage_enabled storage; then
    (
        set -a
        # shellcheck disable=SC1091
        source "$REPO_DIR/lib/lib.sh"
        set +a
        RUN_STAGES storage-post "$REPO_DIR/tests/storage-post.sh"
    )
fi

# Controller-only stages: explicit skips (require the ansible controller).
SKIP_CONTROLLER_STAGE bmc-events   "controller-side Redfish scan — run via the ansible playbook"
SKIP_CONTROLLER_STAGE tdx-vm       "TDX chain needs controller orchestration — run via the ansible playbook"
SKIP_CONTROLLER_STAGE attestation  "recorded by tdx-vm.sh — run via the ansible playbook"
SKIP_CONTROLLER_STAGE cross-node   "cross-node consistency — run via the ansible playbook"

# Report + evidence.
python3 "$REPO_DIR/reporting/report.py" --results-dir "$RESULTS_DIR" \
    --report-path "$OUT/report.md" || echo "report rendering failed" >&2
python3 "$REPO_DIR/reporting/evidence.py" --results-dir "$RESULTS_DIR" \
    --out "$OUT/evidence.md" || echo "evidence collection failed" >&2

# Reproduction section: valid env file with the effective values.
{
    echo ""
    echo "## Reproduction"
    echo ""
    echo "Framework: $FRAMEWORK_SHA"
    echo "Run id: $RUN_ID"
    echo "Host: $(hostname -s)"
    echo ""
    echo "Effective variables (save as a file, then: run_tests.sh --env <file>):"
    echo ""
    echo '```'
    grep -vE '^\s*(#|$)' "$REPO_DIR/tests.env.example" | while IFS= read -r line; do
        var="${line%%=*}"
        val="${!var:-}"
        echo "$var=$val"
    done
    echo '```'
    echo ""
    echo "Stages run: $STAGES"
} >> "$OUT/report.md"

echo "[$RUN_ID] done — artifacts in $OUT" >&2
if [ -n "$FAILED_STAGES" ]; then
    echo "[$RUN_ID] failed stages:$FAILED_STAGES" >&2
    $STRICT && exit 1
fi
exit 0
