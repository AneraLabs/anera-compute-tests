#!/bin/bash
# Storage stage: NVMe presence, mounts, SMART health, critical warnings,
# media errors and percent-used (wear).
#
# Env:
#   STORAGE_MAX_PCT_USED    required integer ceiling for "Percentage Used"
#   STORAGE_EXPECTED_MOUNTS "true"/"false" (default true): require a mounted partition
#   PUSHGATEWAY_URL         optional pushgateway endpoint (per-device nvme_pct_used,
#                           nvme_media_errors pushed)
#   BURNIN_DIR              base dir (default /var/log/compute-tests); records.jsonl
#                           is written under $BURNIN_DIR/results
#   BURNIN_DEV_LIST         optional override for the device list (newline-separated
#                           absolute device paths); production default is the sorted
#                           glob /dev/nvme*n1. For test stubbing only.
#   STORAGE_MOUNT_EXEMPT    space-separated device names whose mounted check is
#                           skipped (e.g. a co-installed foreign OS disk that must
#                           not be touched). SMART/wear checks still run.
#
# Exits non-zero on any failure; the runner uses failed_when: false and reads records.
set -uo pipefail

# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status storage starting

STORAGE_MAX_PCT_USED="${STORAGE_MAX_PCT_USED:?STORAGE_MAX_PCT_USED is required}"
EXPECT_MOUNTS="${STORAGE_EXPECTED_MOUNTS:-true}"
FAIL=0
COUNT=0

# Device list: overridable for tests; production default is the glob.
if [ -n "${BURNIN_DEV_LIST:-}" ]; then
    DEVICES="$(printf '%s\n' "$BURNIN_DEV_LIST" | sort)"
else
    DEVICES="$(compgen -G '/dev/nvme*n1' | sort)"
fi

if [ -z "$DEVICES" ]; then
    record 1 storage nvme_present fail "0" ">= 1" "no NVMe devices found"
    record 1 storage summary fail "0 NVMe with failures" ""
    stage_status storage failed
    exit 1
fi

for d in $DEVICES; do
    devname=$(basename "$d")
    COUNT=$((COUNT + 1))

    # 1. Presence is proven by the glob itself.
    record 1 storage "$devname/nvme_present" pass "$devname" "present"

    # 2. Mounted check (any partition of the device), unless exempted.
    if [ "$EXPECT_MOUNTS" = "true" ]; then
        if [[ " ${STORAGE_MOUNT_EXEMPT:-} " == *" $devname "* ]]; then
            if [ "${BURNIN_STRICT:-false}" = "true" ]; then
                record 1 storage "$devname/mounted" fail "$devname" "mounted" "mount check skipped (STORAGE_MOUNT_EXEMPT) — skipped tests block sign-off"
                FAIL=1
            else
                record 1 storage "$devname/mounted" skip "$devname" "mounted" "excluded from mount check (STORAGE_MOUNT_EXEMPT)"
            fi
        elif findmnt -rn -o SOURCE 2>/dev/null | grep -qE "^/dev/${devname}p[0-9]"; then
            record 1 storage "$devname/mounted" pass "$devname mounted" "mounted"
        else
            record 1 storage "$devname/mounted" fail "$devname unmounted" "mounted" "$devname has no mounted partition"
            FAIL=1
        fi
    fi

    # 3. SMART health.
    smart_out="$(sudo -n smartctl -H "$d" 2>/dev/null || true)"
    if grep -q PASSED <<<"$smart_out"; then
        record 1 storage "$devname/nvme_smart" pass "$devname PASSED" "PASSED"
    else
        record 1 storage "$devname/nvme_smart" fail "$devname not PASSED" "PASSED" "$(tail -n 1 <<<"$smart_out")"
        FAIL=1
    fi

    # 4. Parse smartctl -a attributes.
    smart_all="$(sudo -n smartctl -a "$d" 2>/dev/null || true)"

    crit_raw="$(awk -F': *' '/Critical Warning/ {print $2}' <<<"$smart_all" | head -n 1)"
    media_raw="$(awk -F': *' '/Media and Data Integrity Errors/ {print $2}' <<<"$smart_all" | head -n 1)"
    pct_raw="$(awk -F': *' '/Percentage Used/ {print $2}' <<<"$smart_all" | head -n 1 | tr -d ' %')"

    # Missing percentage is a skip, not a failure (some devices report none).
    PCT=""
    if [[ "$pct_raw" =~ ^[0-9]+$ ]]; then
        PCT="$pct_raw"
    fi

    # Critical warnings and media errors must fail closed when unparseable.
    if [[ "$crit_raw" =~ ^0x[0-9a-fA-F]+$ ]]; then
        CRIT=$((crit_raw))
    elif [[ "$crit_raw" =~ ^[0-9]+$ ]]; then
        CRIT=$((10#$crit_raw))
    else
        CRIT=""
        record 1 storage "$devname/nvme_critical_warning" fail "$devname" "0" "unparseable critical warning count${crit_raw:+: $crit_raw}"
        FAIL=1
    fi

    if [[ "$media_raw" =~ ^[0-9]+$ ]]; then
        MEDIA="$media_raw"
    else
        MEDIA=""
        record 1 storage "$devname/nvme_media_errors" fail "$devname" "0" "unparseable media errors count${media_raw:+: $media_raw}"
        FAIL=1
    fi

    # 5. Metrics: wear + media errors per device. Each family gets its own
    # grouping-key suffix — a shared suffix would make the second PUT
    # replace the first family (that's why nvme_pct_used never survived).
    if [ -n "$PCT" ]; then
        push_metric "/devpct/$devname" "nvme_pct_used{dev=\"$devname\",run=\"$RUN_ID\"} $PCT"
        if [ "$PCT" -gt "$STORAGE_MAX_PCT_USED" ]; then
            record 1 storage "$devname/nvme_pct_used" fail "${PCT}%" "<= ${STORAGE_MAX_PCT_USED}%" "$devname"
            FAIL=1
        else
            record 1 storage "$devname/nvme_pct_used" pass "${PCT}%" "<= ${STORAGE_MAX_PCT_USED}%" "$devname"
        fi
    fi

    if [ -n "$MEDIA" ]; then
        push_metric "/devmedia/$devname" "nvme_media_errors{dev=\"$devname\",run=\"$RUN_ID\"} $MEDIA"
        if [ "$MEDIA" -gt 0 ]; then
            record 1 storage "$devname/nvme_media_errors" fail "$MEDIA" "0" "$devname"
            FAIL=1
        else
            record 1 storage "$devname/nvme_media_errors" pass "$MEDIA" "0" "$devname"
        fi
    fi

    if [ -n "$CRIT" ] && [ "$CRIT" -gt 0 ]; then
        record 1 storage "$devname/nvme_critical_warning" fail "$CRIT" "0" "$devname"
        FAIL=1
    elif [ -n "$CRIT" ]; then
        record 1 storage "$devname/nvme_critical_warning" pass "$CRIT" "0" "$devname"
    fi
done

if [ "$FAIL" -eq 0 ]; then
    record 1 storage summary pass "$COUNT NVMe clean" ""
else
    record 1 storage summary fail "$COUNT NVMe with failures" ""
fi

if [ "$FAIL" -eq 0 ]; then
    stage_status storage passed
else
    stage_status storage failed
fi
exit "$FAIL"
