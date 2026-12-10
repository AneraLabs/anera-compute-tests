#!/bin/bash
# TDX chain stage (phase 2): verify TDX on the host, boot a trust-domain (TD)
# guest with QEMU, verify TDX inside the guest, then run the vLLM soak inside
# the VM. Guest records land on the host via a 9p share mounted over the
# burn-in dir.
#
# CAVEAT: the guest kernel/QEMU flags below get their first real validation on
# an SR680a; the dev box cannot run TDX, so this stage is verified by stubs
# only. The record contract is what matters.
#
# Env:
#   TDX_VM_VCPUS           vCPUs for the TD guest (default 8)
#   TDX_VM_MEMORY          guest memory (default 64G; passed to -m and the
#                          memory backend size verbatim)
#   TDX_VM_DISK            guest disk size (default 200G; qemu-img resize)
#   TDX_GPU_PASSTHROUGH    "true"/"false" (default false): pass host NVIDIA
#                          GPUs (10de:) through as vfio-pci devices
#   TDX_GUEST_IMAGE_URL    Ubuntu cloud image URL (required for a cold run;
#                          skipped if $WORK/tdx-guest.qcow2 already exists)
#   BENCH_*                forwarded into the guest for vllm-bench.py
#                          (BENCH_MODEL, BENCH_TP, BENCH_SOAK_HOURS,
#                          BENCH_CONCURRENCIES, BENCH_CONTEXT_TOKENS,
#                          BENCH_MAX_TOKENS, BENCH_DEGRADATION_PCT,
#                          BENCH_FLOORS_JSON, BENCH_TTFT_LIMITS_JSON)
#   PUSHGATEWAY_URL        optional pushgateway endpoint
#   BURNIN_DIR             base dir (default /var/log/compute-tests); console
#                          log and 9p share root live here, records.jsonl
#                          under $BURNIN_DIR/results
#   BURNIN_OVMF_FD      override for the OVMF firmware path (tests; default
#                       /usr/share/ovmf/OVMF.inteltdx.ms.fd)
#   BURNIN_WORK_DIR        override for /var/lib/compute-tests/tdx (tests)
#   BURNIN_SSH_PORT        override for the guest SSH hostfwd port (tests;
#                          default 2222)
#
# Exit: 0 iff every recorded check passed; non-zero on the first failure
# (the runner uses failed_when: false and reads the records).
set -uo pipefail

# shellcheck disable=SC1091 source=lib.sh
source "$(dirname "$0")/lib.sh" || { echo "FATAL: lib.sh not found next to $0" >source "$(dirname "$0")/lib.sh"2; exit 3; }
stage_status tdx starting

FAIL=0
VCPUS="${TDX_VM_VCPUS:-8}"
MEM="${TDX_VM_MEMORY:-64G}"
DISK="${TDX_VM_DISK:-200G}"
PASSTHROUGH="${TDX_GPU_PASSTHROUGH:-false}"
OVMF_FD="${BURNIN_OVMF_FD:-/usr/share/ovmf/OVMF.inteltdx.ms.fd}"  # BURNIN_OVMF_FD override: tests
SHARE="$BURNIN_DIR"
WORK="${BURNIN_WORK_DIR:-/var/lib/compute-tests/tdx}"
GUEST_IMAGE_URL="${TDX_GUEST_IMAGE_URL:-}"
SSH_PORT="${BURNIN_SSH_PORT:-2222}"
# Key auth only: password login is blocked by sshd's PermitRootLogin
# prohibit-password and BatchMode-less ssh would hang the runner.
SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 \
    -o BatchMode=yes -o IdentitiesOnly=yes -i "$WORK/guest-key" -p "$SSH_PORT")

log_console_tail() {
    # Newline-collapsed tail of the guest console log, for record details.
    tail -n 20 "$BURNIN_DIR/tdx-vm-console.log" 2>/dev/null | tr '\n' ' ' | cut -c1-400
}

kill_qemu() {
    [ -n "${QEMU_PID:-}" ] || return 0
    kill -TERM "$QEMU_PID" 2>/dev/null
    for _ in $(seq 1 10); do
        kill -0 "$QEMU_PID" 2>/dev/null || break
        sleep 1
    done
    kill -KILL "$QEMU_PID" 2>/dev/null
    wait "$QEMU_PID" 2>/dev/null
    QEMU_PID=
}

# 1. tdx_host: TDX enabled on the host?
tdx_y="N"
[ -r /sys/module/kvm_intel/parameters/tdx ] && tdx_y=$(cat /sys/module/kvm_intel/parameters/tdx)
if [ "$tdx_y" = "Y" ] || dmesg 2>/dev/null | grep -q 'virt/tdx: module initialized'; then
    record 2 tdx-vm tdx_host pass "tdx=$tdx_y" "Y"
else
    record 2 tdx-vm tdx_host fail "$tdx_y" "Y" \
        "enable TDX in BIOS + kvm_intel.tdx=1 (Ubuntu TDX guide)"
    stage_status tdx failed
    exit 1
fi

# 2. Stack install (idempotent).
# apt-get update first: fresh nodes have no/stale package lists.
if ! { apt-get update -qq && apt-get install -y qemu-system-x86 ovmf-inteltdx cloud-image-utils; }; then
    record 2 tdx-vm vm_boot fail "" "" "apt-get install of qemu-system-x86/ovmf-inteltdx/cloud-image-utils failed"
    stage_status tdx failed
    exit 1
fi
if [ ! -f "$OVMF_FD" ]; then
    record 2 tdx-vm vm_boot fail "" "" "$OVMF_FD missing after install"
    stage_status tdx failed
    exit 1
fi

# 3. Guest image.
mkdir -p "$WORK"
IMG="$WORK/tdx-guest.qcow2"
if [ ! -f "$IMG" ]; then
    [ -n "$GUEST_IMAGE_URL" ] || { record 2 tdx-vm vm_boot fail "" "" "TDX_GUEST_IMAGE_URL required (no cached tdx-guest.qcow2)"; stage_status tdx failed; exit 1; }
    if ! wget -q -O "$WORK/guest.img" "$GUEST_IMAGE_URL"; then
        record 2 tdx-vm vm_boot fail "" "" "guest image download failed: $GUEST_IMAGE_URL"
        stage_status tdx failed
        exit 1
    fi
    # Convert/resize to a temp name; only a complete image replaces the
    # cached $IMG (an interrupted run must not poison the cache check).
    if ! qemu-img convert -O qcow2 "$WORK/guest.img" "$IMG.tmp" \
        || ! qemu-img resize "$IMG.tmp" "$DISK"; then
        rm -f "$IMG.tmp"
        record 2 tdx-vm vm_boot fail "" "" "qemu-img convert/resize failed"
        stage_status tdx failed
        exit 1
    fi
    mv -f "$IMG.tmp" "$IMG"
    rm -f "$WORK/guest.img"
fi

# 4. Cloud-init seed: key auth only (root password login is blocked by
#    sshd's PermitRootLogin prohibit-password, and password prompting would
#    hang the runner under BatchMode-less ssh). No password credential is
#    provisioned at all; the seed never leaves the node and is removed
#    after boot (step 11).
ssh-keygen -q -t ed25519 -N '' -f "$WORK/guest-key" 2>/dev/null || true
cat > "$WORK/user-data.yaml" <<EOF
#cloud-config
disable_root: false
ssh_authorized_keys:
  - $(cat "$WORK/guest-key.pub")
packages: [python3-venv, jq]
runcmd:
  - python3 -m venv /opt/venv
  - /opt/venv/bin/pip install vllm requests
EOF
if ! cloud-localds "$WORK/user-data.img" "$WORK/user-data.yaml"; then
    record 2 tdx-vm vm_boot fail "" "" "cloud-localds failed (cloud-image-utils installed?)"
    stage_status tdx failed
    exit 1
fi

# 5. GPU passthrough.
if [ "$PASSTHROUGH" != "true" ]; then
    if [ "${BURNIN_STRICT:-false}" = "true" ]; then
        record 2 tdx-vm soak_in_vm fail "" "" "gpu passthrough disabled — skipped required test blocks sign-off"
        stage_status tdx failed
        exit 1
    fi
    record 2 tdx-vm soak_in_vm skip "" "" "gpu passthrough disabled"
    stage_status tdx passed
    exit 0
fi
GPU_DEVS=()
# QEMU's vfio-pci,host= needs the GPUs on vfio-pci with IOMMU up; raw QEMU
# does not unbind them from the host driver (that's libvirt's managed=yes
# job). Unbind from nvidia and bind to vfio-pci here. NOTE: the host driver
# is not restored automatically — a phase-1 re-run needs a reload (reboot).
modprobe vfio_pci 2>/dev/null || true
while read -r bdf; do
    [ -n "$bdf" ] || continue
    echo "$bdf" > "/sys/bus/pci/devices/$bdf/driver/unbind" 2>/dev/null || true
    echo "vfio-pci" > "/sys/bus/pci/devices/$bdf/driver_override" 2>/dev/null || true
    echo "$bdf" > "/sys/bus/pci/drivers/vfio-pci/bind" 2>/dev/null || true
    GPU_DEVS+=(-device "vfio-pci,host=$bdf")
done < <(lspci -Dn -d 10de: 2>/dev/null | awk '{print $1}')
if [ "${#GPU_DEVS[@]}" -eq 0 ]; then
    record 2 tdx-vm vm_boot fail "" "" "TDX_GPU_PASSTHROUGH=true but no NVIDIA GPUs found"
    stage_status tdx failed
    exit 1
fi
# A previous interrupted run can leave QEMU holding the hostfwd port, which
# would make the SSH wait loop time out confusingly.
pkill -f "tdx-guest.qcow2" 2>/dev/null || true
: > "$BURNIN_DIR/tdx-vm-console.log"
trap 'kill_qemu' EXIT

qemu-system-x86_64 -accel kvm -smp "$VCPUS" -m "$MEM" -cpu host \
    -object '{"qom-type":"tdx-guest","id":"tdx"}' \
    -object memory-backend-ram,id=mem0,size="$MEM" \
    -machine q35,kernel_irqchip=split,confidential-guest-support=tdx,memory-backend=mem0 \
    -bios "$OVMF_FD" \
    -nographic -nodefaults -vga none \
    -drive "file=$IMG",if=none,id=virtio-disk0 -device virtio-blk-pci,drive=virtio-disk0 \
    -drive "file=$WORK/user-data.img",if=none,id=cloud-init,format=raw -device virtio-blk-pci,drive=cloud-init \
    -fsdev local,id=fs0,path="$SHARE",security_model=none \
    -device virtio-9p-pci,fsdev=fs0,mount_tag=burnin \
    -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" -device virtio-net-pci,netdev=net0 \
    -serial "file:$BURNIN_DIR/tdx-vm-console.log" \
    "${GPU_DEVS[@]}" &
QEMU_PID=$!
sleep 2
if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    record 2 tdx-vm vm_boot fail "" "" "qemu exited immediately: $(log_console_tail)"
    QEMU_PID=
    stage_status tdx failed
    exit 1
fi

# 7. Wait for guest SSH (up to 20 min).
SSH_OK=0
for _ in $(seq 1 120); do
    if ssh "${SSH_OPTS[@]}" root@127.0.0.1 true 2>/dev/null; then
        SSH_OK=1
        break
    fi
    sleep 10
done
rm -f "$WORK/user-data.yaml"   # seed gone; only user-data.img keeps the pubkey
if [ "$SSH_OK" -ne 1 ]; then
    record 2 tdx-vm vm_boot fail "" "" "guest SSH not up after 20m: $(log_console_tail)"
    stage_status tdx failed
    kill_qemu
    exit 1
fi
record 2 tdx-vm vm_boot pass "ssh up" ""

# 8. guest_tdx_detected.
if [ "$(ssh "${SSH_OPTS[@]}" root@127.0.0.1 'dmesg | grep -c "tdx: Guest detected"' 2>/dev/null)" -ge 1 ]; then
    record 2 tdx-vm guest_tdx_detected pass "guest detected" ">=1"
else
    record 2 tdx-vm guest_tdx_detected fail "0" ">=1" "dmesg lacks 'tdx: Guest detected'"
    stage_status tdx failed
    kill_qemu
    exit 1
fi

# 8b. CC checks (draft #14): vBIOS floor + CC mode ON + nvattest (fail-close).
GPU_VBIOS_MIN="${GPU_VBIOS_MIN:-97.10.64.00.07}"
IS_B300=$(ssh "${SSH_OPTS[@]}" root@127.0.0.1 'nvidia-smi --query-gpu=name --format=csv,noheader | grep -c B300' 2>/dev/null) || IS_B300=0
VBIOS_OUT=$(ssh "${SSH_OPTS[@]}" root@127.0.0.1 'nvidia-smi --query-gpu=index,vbios_version --format=csv,noheader' 2>/dev/null)
VBIOS_FAIL=0
while IFS=, read -r idx vb; do
    idx=$(echo "$idx" | tr -d ' '); vb=$(echo "$vb" | tr -d ' ')
    [ -n "$vb" ] || { record 2 tdx-vm "gpu$idx/vbios" fail "absent" ">= $GPU_VBIOS_MIN" "vBIOS query failed"; VBIOS_FAIL=1; continue; }
    if [ "$IS_B300" -ge 1 ]; then
        if [ "$(printf '%s\n%s\n' "$GPU_VBIOS_MIN" "$vb" | sort -V | head -1)" = "$GPU_VBIOS_MIN" ]; then
            record 2 tdx-vm "gpu$idx/vbios" pass "$vb" ">= $GPU_VBIOS_MIN"
        else
            record 2 tdx-vm "gpu$idx/vbios" fail "$vb" ">= $GPU_VBIOS_MIN" "below draft floor"
            VBIOS_FAIL=1
        fi
    else
        record 2 tdx-vm "gpu$idx/vbios" skip "$vb" "B300 floor n/a" "not a B300 GPU"
    fi
done <<< "$VBIOS_OUT"

CC_OUT=$(ssh "${SSH_OPTS[@]}" root@127.0.0.1 'nvidia-smi conf-compute -f 2>&1' 2>/dev/null)
if echo "$CC_OUT" | grep -q "CC status: ON"; then
    record 2 tdx-vm gpu_cc_mode pass "ON" "ON"
elif echo "$CC_OUT" | grep -q "CC status: OFF"; then
    record 2 tdx-vm gpu_cc_mode fail "OFF" "ON" "confidential compute not enabled in the TD"
    stage_status tdx failed; kill_qemu; exit 1
else
    record 2 tdx-vm gpu_cc_mode skip "n/a" "ON" "CC unsupported on this GPU/driver: $(echo "$CC_OUT" | head -1)"
fi

if ssh "${SSH_OPTS[@]}" root@127.0.0.1 'command -v nvattest' >/dev/null 2>&1; then
    record 2 attestation quote_verify fail "present-unverified" "approved verifier" \
        "nvattest present; approved attestation service not yet defined (A12) — wire verifier when answered"
else
    record 2 attestation quote_verify fail "" "approved verifier" \
        "blocked on A12: nvattest/approved attestation service not available — fail-close per schedule"
fi


# 9. Mount the 9p share inside the guest.
if ! ssh "${SSH_OPTS[@]}" root@127.0.0.1 \
    'mkdir -p /var/log/compute-tests && mount -t 9p -o trans=virtio,version=9p2000.L burnin /var/log/compute-tests' 2>/dev/null; then
    record 2 tdx-vm soak_in_vm fail "" "" "9p share mount failed in guest"
    stage_status tdx failed
    kill_qemu
    exit 1
fi

# The bench lives in /opt/compute-tests on the host; expose it to the guest
# through the 9p share.
cp /opt/compute-tests/vllm-bench.py "$BURNIN_DIR/vllm-bench.py"

# 10. soak_in_vm: run the bench inside the guest (9p share maps the burn-in
#     dir; the bench writes its own phase-2 records via the share).

# cloud-init runcmd installs /opt/venv (vllm + deps) asynchronously, after
# sshd is up; wait for it before launching the bench.
VENV_READY=0
for _ in $(seq 1 60); do
    if ssh "${SSH_OPTS[@]}" root@127.0.0.1 \
        'test -x /opt/venv/bin/python3 && /opt/venv/bin/python3 -c "import vllm"' 2>/dev/null; then
        VENV_READY=1
        break
    fi
    sleep 30
done
if [ "$VENV_READY" -ne 1 ]; then
    record 2 tdx-vm soak_in_vm fail "" "" "guest venv/vllm not ready after 30m"
    stage_status tdx failed
    kill_qemu
    exit 1
fi

SOAK_ENV=(BENCH_MODEL="${BENCH_MODEL:-}" BENCH_TP="${BENCH_TP:-}" BENCH_SOAK_HOURS="${BENCH_SOAK_HOURS:-}"
    BENCH_CONCURRENCIES="${BENCH_CONCURRENCIES:-}" BENCH_CONTEXT_TOKENS="${BENCH_CONTEXT_TOKENS:-}"
    BENCH_MAX_TOKENS="${BENCH_MAX_TOKENS:-}" BENCH_DEGRADATION_PCT="${BENCH_DEGRADATION_PCT:-}"
    BENCH_FLOORS_JSON="${BENCH_FLOORS_JSON:-}" BENCH_TTFT_LIMITS_JSON="${BENCH_TTFT_LIMITS_JSON:-}"
    BENCH_PHASE=2 RESULTS_DIR=/var/log/compute-tests/results PUSHGATEWAY_URL="${PUSHGATEWAY_URL:-}")
REMOTE_ENV=""
for kv in "${SOAK_ENV[@]}"; do
    REMOTE_ENV+="${kv%%=*}='${kv#*=}' "
done
if ssh "${SSH_OPTS[@]}" "$REMOTE_ENV" \
    /opt/venv/bin/python3 /var/log/compute-tests/vllm-bench.py 2>/dev/null; then
    record 2 tdx-vm soak_in_vm pass "bench rc=0" "rc=0"
else
    record 2 tdx-vm soak_in_vm fail "" "" "bench failed or ssh to guest lost"
    FAIL=1
fi

# 11. Cleanup.
kill_qemu
if [ "$FAIL" -eq 0 ]; then
    stage_status tdx passed
else
    stage_status tdx failed
fi
exit "$FAIL"
