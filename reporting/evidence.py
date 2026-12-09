#!/usr/bin/env python3
"""Assemble the per-node acceptance evidence pack.

Collects: node identity (serial, hostname), GPU inventory (UUIDs, memory,
driver), drive identities, NIC/port map, software versions, the exact
commands the suite runs, and the deduped pass/fail records. Output:
<results-dir>/evidence.md — fetched back and committed under docs/evidence/
per the acceptance doc ("Attach timestamped per-node pass/fail results ...").

Usage: evidence.py [--results-dir DIR] [--out PATH]
Exit 0 always — evidence collection must not fail the play; a collection
error is recorded in the pack itself.
"""
import argparse
import json
import subprocess
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

RESULTS_DIR = Path("/var/log/compute-tests/results")
OUT = Path("/var/log/compute-tests/evidence.md")


def run(cmd, label, section, lines, fail_ok=True):
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        text = out.stdout.strip()
        if not text and not fail_ok:
            lines.append(f"### {section}: `{label}` FAILED (no output)")
            return
        lines.append(f"### {section}: `{label}`")
        lines.append("```")
        lines.append(text if text else "(no output)")
        lines.append("```")
    except Exception as exc:
        lines.append(f"### {section}: `{label}` ERROR: {exc}")


def load_records(results_dir):
    path = results_dir / "records.jsonl"
    if not path.exists():
        return {}
    latest = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if line:
            r = json.loads(line)
            latest[(r["phase"], r["stage"], r["test"])] = r
    return latest


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--results-dir", default=str(RESULTS_DIR))
    ap.add_argument("--out", default=str(OUT))
    args = ap.parse_args()
    results_dir = Path(args.results_dir)
    lines = []
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    lines.append(f"# Evidence pack — {socket_hostname()}")
    lines.append("")
    lines.append(f"*Generated:* {now}")
    lines.append("")

    # Node identity
    lines.append("## Node identity")
    run(["hostname", "-f"], "hostname -f", "Node identity", lines)
    run(["dmidecode", "-s", "system-serial-number"], "system serial", "Node identity", lines)
    run(["dmidecode", "-s", "baseboard-serial-number"], "board serial", "Node identity", lines)
    lines.append("")

    # GPU inventory
    lines.append("## GPU inventory")
    run(["nvidia-smi", "--query-gpu=index,name,uuid,memory.total,serial,"
         "driver_version,vbios_version", "--format=csv"],
        "nvidia-smi inventory", "GPU inventory", lines)
    run(["nvidia-smi", "-L"], "nvidia-smi -L (MIG devices)", "GPU inventory", lines)
    lines.append("")

    # Drive identities
    lines.append("## Drives")
    run(["lsblk", "-rno", "NAME,TYPE,SIZE,SERIAL,MOUNTPOINT", "/dev/nvme*"],
        "NVMe identities + mounts", "Drives", lines)
    run(["bash", "-c", "for d in /dev/nvme*n1; do smartctl -i \"$d\" 2>/dev/null | "
         "grep -E 'Model Number|Serial Number|Firmware Version'; done"],
        "SMART identity per NVMe", "Drives", lines)
    lines.append("")

    # NIC / port map
    lines.append("## NICs / ports")
    run(["bash", "-c", "lspci -Dnn | grep -Ei 'ethernet|infiniband|network'"],
        "network PCI devices", "NICs / ports", lines)
    run(["bash", "-c", "for i in /sys/class/infiniband/*; do echo \"$i:\"; "
         "ibstat \"$i\" 2>/dev/null | grep -E 'State|Rate|Width|Port'; done"],
        "IB port states", "NICs / ports", lines)
    run(["ip", "-br", "addr"], "interface addresses", "NICs / ports", lines)
    lines.append("")

    # Software versions
    lines.append("## Software versions")
    run(["uname", "-r"], "kernel", "Software versions", lines)
    run(["nvidia-smi", "--query-gpu=driver_version", "--format=csv,noheader",
         "-i", "0"], "driver", "Software versions", lines)
    run(["nvcc", "--version"], "CUDA toolkit", "Software versions", lines)
    run(["bash", "-c", "dpkg -l | grep -E 'nvidia-fabricmanager|datacenter-gpu-manager|libnccl' | awk '{print $2, $3}'"],
        "NVIDIA packages", "Software versions", lines)
    run(["bash", "-c", "python3 -c 'import sglang, sys; print(\"sglang\", sglang.__version__)' 2>/dev/null "
         "|| python3 -c 'import vllm, sys; print(\"vllm\", vllm.__version__)' 2>/dev/null "
         "|| echo 'no serving engine importable'"],
        "serving engine", "Software versions", lines)
    lines.append("")

    # Security state
    lines.append("## Security state")
    run(["bash", "-c", "mokutil --sb-state 2>/dev/null || echo 'mokutil unavailable'"],
        "Secure Boot state", "Security state", lines)
    lines.append("")

    # Commands the suite runs (traceability: exact tools + invocations)
    lines.append("## Suite commands")
    lines.append("```")
    for c in [
        "nvidia-smi --query-gpu=index,name,memory.total,uuid --format=csv,noheader,nounits",
        "nvidia-smi -L -i <idx>",
        "dcgmi diag -r 3 -j",
        "nvidia-smi nvlink -s",
        "nccl-tests/build/all_reduce_perf -b <sweep> -g 8",
        "smartctl -H /dev/nvme<n>n1; smartctl -a /dev/nvme<n>n1",
        "ib_write_bw -d <hca> --report_gbits -D 10 (server) / -D 3 (client, 127.0.0.1)",
        "iperf3 -c <scraper> -t 30 -J",
        "qemu-system-x86_64 -machine q35,kernel_irqchip=split,confidential-guest-support=tdx,...",
    ]:
        lines.append(c)
    lines.append("```")
    lines.append("")

    # Verdict table
    lines.append("## Acceptance results (deduped, latest per check)")
    records = load_records(results_dir)
    by_phase = defaultdict(list)
    for r in records.values():
        by_phase[r["phase"]].append(r)
    for phase, title in (("1", "Phase 1 — hardware acceptance"),
                         ("2", "Phase 2 — TDX chain + soak")):
        lines.append(f"### {title}")
        if not by_phase.get(phase):
            lines.append("No records.")
            lines.append("")
            continue
        lines.append("| Stage | Test | Result | Measured | Threshold | Detail |")
        lines.append("|---|---|---|---|---|---|")
        for r in sorted(by_phase[phase], key=lambda r: (r["stage"], r["test"])):
            lines.append(f"| {r['stage']} | {r['test']} | {r['status'].upper()} "
                         f"| {r['measured'] or '—'} | {r['threshold'] or '—'} "
                         f"| {r['detail'] or ''} |")
        lines.append("")
    # Raw stage outputs (tail-capped so the pack stays bounded).
    lines.append("## Raw stage outputs")
    raw_globs = [
        results_dir.parent / "dcgm-diag-pre.log", results_dir.parent / "dcgm-diag-pre.json",
        results_dir.parent / "dcgm-diag-post.log", results_dir.parent / "dcgm-diag-post.json",
        results_dir.parent / "nccl-allreduce.log", results_dir.parent / "iperf3.err",
    ]
    raw_globs += sorted(results_dir.glob("raw-*.txt"))
    raw_globs += sorted(results_dir.parent.glob("ib-*-client.log"))
    soak_log = results_dir.parent / "soak-serve.log"
    for f in raw_globs:
        if not f.exists() or f.stat().st_size == 0:
            continue
        text = f.read_text(errors="replace").splitlines()
        lines.append(f"### {f.name} ({len(text)} lines)")
        lines.append("```")
        tail = text[-100:]
        if len(text) > 100:
            lines.append(f"...(truncated, {len(text)} total)")
        lines.extend(tail)
        lines.append("```")
    if soak_log.exists():
        text = soak_log.read_text(errors="replace").splitlines()
        lines.append(f"### soak-serve.log (last 100 of {len(text)} lines)")
        lines.append("```")
        lines.extend(text[-100:])
        lines.append("```")
    lines.append("")

    out = Path(args.out)
    out.write_text("\n".join(lines) + "\n")
    print(f"evidence written to {out}")
    return 0


def socket_hostname():
    try:
        return __import__("socket").gethostname().split(".")[0]
    except Exception:
        return "unknown"


if __name__ == "__main__":
    raise SystemExit(main())
