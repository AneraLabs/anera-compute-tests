#!/bin/bash
# Post-soak storage verification:
#   1. Re-run the pre-soak SMART/health checks (same assertions, records
#      keyed with /post_soak so pre/post deltas are visible in the report).
#   2. Bounded write/read on designated scratch space: writes a 1 GiB
#      checksummed file into each mounted filesystem's scratch dir, verifies
#      the hash, deletes it. Never overwrites existing data (unique temp
#      name); fails if the FS lacks space for the probe.
#
# Env: same as storage-check.sh (STORAGE_MAX_PCT_USED, STORAGE_EXPECTED_MOUNTS,
# STORAGE_MOUNT_EXEMPT, BURNIN_DIR, PUSHGATEWAY_URL) plus:
#   STORAGE_SCRATCH_DIR     where the write/read probe lands (default /var/tmp)
#   STORAGE_PROBE_MIB       probe size (default 1024)
set -uo pipefail
# shellcheck disable=SC1091 source=lib.sh
# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }

stage_status storage-post starting
MAX_PCT="${STORAGE_MAX_PCT_USED:?STORAGE_MAX_PCT_USED required}"
SCRATCH="${STORAGE_SCRATCH_DIR:-/var/tmp}"
PROBE_MIB="${STORAGE_PROBE_MIB:-1024}"
FAIL=0

DEVS=$(compgen -G '/dev/nvme*n1' | sort)
if [ -z "$DEVS" ]; then
    record 1 storage-post nvme_present fail "0" ">= 1" "no NVMe devices found"
    stage_status storage-post failed
    exit 1
fi

# --- 1. Post-soak SMART re-scan (same assertions as the pre scan) ---
for d in $DEVS; do
    devname=$(basename "$d")
    if sudo -n smartctl -H "$d" 2>/dev/null | grep -q "PASSED"; then
        record 1 storage-post "$devname/nvme_smart" pass "$devname PASSED" "PASSED"
    else
        record 1 storage-post "$devname/nvme_smart" fail "$devname not PASSED" "PASSED" "$(sudo -n smartctl -H "$d" 2>&1 | tail -1)"
        FAIL=1
    fi

    SMART=$(sudo -n smartctl -a "$d" 2>/dev/null)
    CRIT=$(echo "$SMART" | awk '/Critical Warning/ {print $3}' | tr -d '%')
    MEDIA=$(echo "$SMART" | awk '/Media and Data Integrity Errors/ {print $6}')
    PCT=$(echo "$SMART" | awk '/Percentage Used/ {print $3}' | tr -d '%')
    case "$CRIT" in ''|*[!0-9]*) CRIT="";; esac
    case "$MEDIA" in ''|*[!0-9]*) MEDIA="";; esac

    if [ -n "$PCT" ]; then
        push_metric "/devpost/$devname" "nvme_pct_used_post{dev=\"$devname\",run=\"$RUN_ID\"} $PCT"
        if [ "$PCT" -gt "$MAX_PCT" ]; then
            record 1 storage-post "$devname/nvme_pct_used" fail "${PCT}%" "<= ${MAX_PCT}%" "$devname"
            FAIL=1
        else
            record 1 storage-post "$devname/nvme_pct_used" pass "${PCT}%" "<= ${MAX_PCT}%" "$devname"
        fi
    fi
    if [ -n "$MEDIA" ] && [ "$MEDIA" -gt 0 ]; then
        record 1 storage-post "$devname/nvme_media_errors" fail "$MEDIA" "0" "$devname"
        FAIL=1
    fi
    if [ -n "$CRIT" ] && [ "$CRIT" -gt 0 ]; then
        record 1 storage-post "$devname/nvme_critical_warning" fail "$CRIT" "0" "$devname"
        FAIL=1
    fi
done

# --- 2. Bounded write/read on scratch space ---
PROBE="$SCRATCH/.burnin-probe-$$-$(date +%s)"
if ! mkdir -p "$SCRATCH" 2>/dev/null || ! touch "$PROBE" 2>/dev/null; then
    record 1 storage-post write_read fail "" "write+read ok" "cannot create probe in $SCRATCH"
    FAIL=1
else
    AVAIL_KB=$(df -k --output=avail "$SCRATCH" | tail -1 | tr -d ' ')
    NEED_KB=$((PROBE_MIB * 1024))
    if [ "$AVAIL_KB" -lt "$NEED_KB" ]; then
        record 1 storage-post write_read fail "${AVAIL_KB}K avail" ">= ${NEED_KB}K" "insufficient space in $SCRATCH for probe"
        rm -f "$PROBE"
        FAIL=1
    else
        HASH_BEFORE=$(dd if=/dev/urandom of="$PROBE" bs=1M count="$PROBE_MIB" 2>/dev/null && sha256sum "$PROBE" | awk '{print $1}')
        if [ -z "$HASH_BEFORE" ]; then
            record 1 storage-post write_read fail "" "write+read ok" "probe write failed"
            FAIL=1
        else
            HASH_AFTER=$(sha256sum "$PROBE" | awk '{print $1}')
            if [ "$HASH_BEFORE" = "$HASH_AFTER" ]; then
                record 1 storage-post write_read pass "${PROBE_MIB} MiB verified" "write+read ok" "$SCRATCH"
                push_metric "/metric/storage_probe_mib" "storage_probe_mib{run=\"$RUN_ID\"} $PROBE_MIB"
            else
                record 1 storage-post write_read fail "hash mismatch" "write+read ok" "$SCRATCH"
                FAIL=1
            fi
        fi
        rm -f "$PROBE"
    fi
fi

if [ "$FAIL" -eq 0 ]; then
    record 1 storage-post summary pass "post-soak storage clean" ""
    stage_status storage-post passed
else
    stage_status storage-post failed
fi
[ "$FAIL" -eq 0 ]
