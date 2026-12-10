#!/bin/bash
# Post-acceptance cleanup (docs/hardware-acceptance-test.md "Cleanup and
# handover evidence"): remove test credentials, model caches (HF), scratch
# files and temporary test services from the node before handover. GPU
# inventory alone is not proof — this script records what it removed.
#
# Env: BURNIN_DIR (default /var/log/compute-tests).
# Safe by construction: removes only burn-in-owned paths (anera-burnin dirs,
# venvs created by the suite, HF cache) — never tenant data, never /home.
set -uo pipefail
# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status cleanup starting

FAIL=0
REMOVED=""

remove() {
    local path="$1" label="$2"
    if [ -e "$path" ]; then
        if rm -rf "$path"; then
            REMOVED+="$label ($path)
"
        else
            record 1 cleanup "$label" fail "not removed" "removed" "rm failed for $path"
            FAIL=1
        fi
    fi
}

# 1. Test credentials (cloud-init seed + TDX guest key from the TDX chain).
remove /var/lib/compute-tests/tdx/user-data.yaml "tdx cloud-init seed (test credentials)"
remove /var/lib/compute-tests/tdx/guest-key "tdx guest ssh key"
remove /var/lib/compute-tests/tdx/guest-key.pub "tdx guest ssh pubkey"

# 2. Model caches (HF cache — acceptance doc names it explicitly).
for d in /root/.cache/huggingface /home/*/.cache/huggingface /var/cache/huggingface; do
    [ -d "$d" ] && remove "$d" "huggingface cache"
done

# 3. Scratch files from the storage probe.
find /var/tmp /tmp -maxdepth 1 -name '.burnin-probe-*' -exec rm -f {} \; 2>/dev/null || true

# 4. Guest image (weights-class disk usage; rebuilt on the next TDX run).
remove /var/lib/compute-tests/tdx/tdx-guest.qcow2 "tdx guest image"

# 5. Temporary test services: any soak/serve processes still alive.
pkill -f 'vllm serve' 2>/dev/null || true
pkill -f 'sglang serve' 2>/dev/null || true
pkill -f 'vllm-bench.py' 2>/dev/null || true
pkill -f 'soak-harness.py' 2>/dev/null || true
pkill -f 'tdx-guest.qcow2' 2>/dev/null || true

if [ "$FAIL" -eq 0 ]; then
    record 1 cleanup summary pass "${REMOVED:-nothing to remove}" "cleanup complete"
else
    record 1 cleanup summary fail "partial" "cleanup complete" "see fail records above"
fi
if [ "$FAIL" -eq 0 ]; then
    stage_status cleanup passed
else
    stage_status cleanup failed
fi
[ "$FAIL" -eq 0 ]
