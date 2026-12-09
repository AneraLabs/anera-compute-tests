#!/usr/bin/env python3
"""Consolidated cross-node final burn-in report.

Reads burnin-reports/<node>-run-<id>/records.jsonl (+ soak-measured.json)
for every node and renders: per-node verdict headers (same format as
report.py), a cross-node pass/fail/skip matrix, per-node soak tps per cell,
and a delivery-level verdict (worst per-node phase-1 verdict).

Manual operator tool — never run by the playbook.
Usage: scripts/final-report.py --reports-dir burnin-reports [--run ID] [--out PATH]
"""
import argparse
import json
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path


def load_records(path):
    latest = {}
    if not path.exists():
        return latest
    for line in path.read_text().splitlines():
        line = line.strip()
        if line:
            r = json.loads(line)
            latest[(r["phase"], r["stage"], r["test"])] = r
    return latest


def verdict(records, phase):
    mine = [r for r in records if r["phase"] == str(phase)]
    if any(r["status"] == "fail" for r in mine):
        return "fail"
    if not mine:
        return "skip"
    return "pass"


def node_header(node, records, run_id, run_dir):
    sha_file = run_dir / "framework.sha"
    sha = sha_file.read_text().strip()[:12] if sha_file.exists() else "unknown"
    lines = [f"## {node} — run {run_id} — framework `{sha}`", "",
             "| Phase | Verdict | Counts |", "|---|---|---|"]
    for phase, title in ((1, "1 — hardware acceptance"), (2, "2 — TDX chain + soak")):
        mine = [r for r in records if r["phase"] == str(phase)]
        v = verdict(records, phase)
        counts = defaultdict(int)
        for r in mine:
            counts[r["status"]] += 1
        extra = ""
        if phase == 2:
            gv = next((r["measured"] for r in mine if r["stage"] == "soak-gate"
                       and r["test"] == "gate_verdict"), None)
            if gv:
                extra = f" · gates {gv.split()[0]}"
        lines.append(f"| {title} | {v.upper()} | {counts['pass']} pass · "
                     f"{counts['skip']} skip · {counts['fail']} fail{extra} |")
    fails = [r for r in records if r["status"] == "fail"]
    lines += ["", "Failed checks:"]
    if fails:
        for r in fails:
            lines.append(f"- `{r['stage']}/{r['test']}` — {r['detail'] or '(no detail)'}")
    else:
        lines.append("- none")
    lines.append("")
    return lines


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--reports-dir", default="burnin-reports")
    ap.add_argument("--run", default=None, help="run id; default = latest per node")
    ap.add_argument("--out", default=None)
    args = ap.parse_args()
    root = Path(args.reports_dir)
    # The fetch task writes burnin-reports/<node>-run-<id>/ (flat layout);
    # each dir name carries node and run id.
    node_dirs = [p for p in sorted(root.iterdir())
                 if p.is_dir() and "-run-" in p.name and not p.name.startswith("FINAL")]
    nodes = {}
    for nd in node_dirs:
        node, _, run_id = nd.name.rpartition("-run-")
        if args.run and run_id != args.run:
            continue
        prev = nodes.get(node)
        if prev is None or run_id > prev.name.rpartition("-run-")[2]:
            nodes[node] = nd
    if not nodes:
        print("no node run directories found under", root, file=sys.stderr)
        return 1

    lines = [f"# FINAL burn-in report — {datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')}", ""]
    all_records = {}
    for node, run_dir in sorted(nodes.items()):
        recs = load_records(run_dir / "records.jsonl")
        all_records[node] = recs
        lines += node_header(node, list(recs.values()),
                             run_dir.name.rpartition("-run-")[2], run_dir)

    # Cross-node stage matrix (phase 1).
    stages = sorted({(r["stage"], r["test"]) for recs in all_records.values()
                     for r in recs.values() if r["phase"] == "1"})
    lines += ["## Cross-node check matrix (phase 1)", "",
              "| Stage | Test | " + " | ".join(nodes) + " |",
              "|---|---|" + "---|" * len(nodes)]
    for stage, test in stages:
        row = [stage, test]
        for node in nodes:
            r = all_records[node].get(("1", stage, test))
            row.append(r["status"].upper() if r else "—")
        lines.append("| " + " | ".join(row) + " |")
    lines.append("")

    # Soak tps per cell from soak-measured.json — one table row per cell,
    # columns per node (multi-node readable; single node still tidy).
    lines += ["## Soak throughput per cell (tokens/s)", ""]
    all_cells = sorted({k for run_dir in nodes.values()
                        if (run_dir / "soak-measured.json").exists()
                        for k in json.loads((run_dir / "soak-measured.json").read_text()).get("cells", {})})
    if all_cells:
        lines.append("| Cell | " + " | ".join(sorted(nodes)) + " |")
        lines.append("|---|" + "---|" * len(nodes))
        for cell in all_cells:
            row = [cell]
            for node, run_dir in sorted(nodes.items()):
                sm = run_dir / "soak-measured.json"
                v = json.loads(sm.read_text()).get("cells", {}).get(cell, {}) if sm.exists() else {}
                tps = v.get("tps")
                ttft = v.get("ttft_p50")
                row.append(f"{tps} (ttft {ttft} ms)" if tps else "—")
            lines.append("| " + " | ".join(row) + " |")
    else:
        for node, run_dir in sorted(nodes.items()):
            sm = run_dir / "soak-measured.json"
            lines.append(f"- {node}: no soak-measured.json" if not sm.exists()
                         else f"- {node}: no measured cells")
    lines.append("")

    # Soak latency per cell (ttft/itl p50/p99) — the other half of the
    # acceptance criteria (draft: TTFT/ITL <= 103% of reference).
    if all_cells:
        lines += ["## Soak latency per cell (ms)", "",
                  "| Cell | " + " | ".join(sorted(nodes)) + " |",
                  "|---|" + "---|" * len(nodes)]
        for cell in all_cells:
            row = [cell]
            for node, run_dir in sorted(nodes.items()):
                sm = run_dir / "soak-measured.json"
                v = json.loads(sm.read_text()).get("cells", {}).get(cell, {}) if sm.exists() else {}
                if not v:
                    row.append("—")
                    continue
                row.append(f"ttft {v.get('ttft_p50')}/{v.get('ttft_p99')} · "
                           f"itl {v.get('itl_p50')}/{v.get('itl_p99')}")
            lines.append("| " + " | ".join(row) + " |")
        lines.append("")

    # GSM8K accuracy (draft check 11) from the accuracy records.
    acc_rows = []
    for node, recs in sorted(all_records.items()):
        for r in recs.values():
            if r["stage"] == "accuracy" and r["test"].startswith("accuracy_"):
                acc_rows.append((node, r["test"].replace("accuracy_", ""), r["status"].upper(),
                                 r["measured"], r["threshold"]))
    if acc_rows:
        lines += ["## GSM8K accuracy (draft check 11)", "",
                  "| Node | Slot | Result | Measured | Threshold |",
                  "|---|---|---|---|---|"]
        for node, slot, status, measured, threshold in acc_rows:
            lines.append(f"| {node} | {slot} | {status} | {measured} | {threshold} |")
        lines.append("")

    delivery = worst_phase1(all_records)
    lines += ["## Delivery verdict", "",
              f"**Phase 1 (worst of {len(nodes)} nodes): {delivery.upper()}**"]
    out = args.out or str(root / f"FINAL-{sorted({d.name.rpartition('-run-')[2] for d in nodes.values()})[0]}.md")
    Path(out).write_text("\n".join(lines) + "\n")
    return 0


def worst_phase1(all_records):
    verdicts = [verdict(list(recs.values()), 1) for recs in all_records.values()]
    for bad in ("fail", "skip"):
        if bad in verdicts:
            return bad
    return "pass"


if __name__ == "__main__":
    sys.exit(main())
