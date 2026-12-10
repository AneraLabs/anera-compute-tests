#!/usr/bin/env python3
"""Render burn-in result records into the concise pass/fail report.

Phase 1 = bare-metal hardware acceptance (the DC-facing verdict).
Phase 2 = TDX chain + soak (independent verdict; never flips phase 1).

Exit code: 0 unless phase 1 fails (a phase-1 "skip" — no records — also
exits 0). A phase-2 failure is visible in the report but does not fail the
run (spec verdict rule). --verdicts-only always exits 0; the play gates on
marker-file content.
"""
import argparse
import json
import os
import socket
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

RESULTS_DIR = Path("/var/log/compute-tests/results")
REPORT = Path("/var/log/compute-tests/report.md")

PHASE_TITLES = {
    "1": "Phase 1 — hardware acceptance (bare metal)",
    "2": "Phase 2 — TDX chain + soak",
}


def load_records(results_dir: Path):
    """Parse records.jsonl; latest record per (phase, stage, test) wins."""
    path = results_dir / "records.jsonl"
    if not path.exists():
        return []
    latest = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            r = json.loads(line)
        except json.JSONDecodeError:
            print(f"report: skipping malformed record line: {line[:80]}", file=sys.stderr)
            continue
        latest[(r["phase"], r["stage"], r["test"])] = r
    return list(latest.values())


def verdict(records, phase):
    """fail if any fail; skip if no records; else pass."""
    mine = [r for r in records if r["phase"] == str(phase)]
    if any(r["status"] == "fail" for r in mine):
        return "fail"
    if not mine:
        return "skip"
    return "pass"

def build_header(records, results_dir):
    """Verdict/why header: run id, framework sha, per-phase verdicts with
    counts, failed checks with their detail (the 'why')."""
    run_id = os.environ.get("BURNIN_RUN_ID", "unknown")
    instance = os.environ.get("BURNIN_INSTANCE", socket.gethostname().split(".")[0])
    sha_file = results_dir / "framework.sha"
    sha = sha_file.read_text().strip()[:12] if sha_file.exists() else "unknown"
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    lines = [f"# Burn-in report — {instance} — run {run_id}", "",
             f"*Generated:* {now} · framework: `{sha}`", "", "## Verdict", "",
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
        lines.append(f"| {title} | {v.upper()} | "
                     f"{counts['pass']} pass · {counts['skip']} skip · "
                     f"{counts['fail']} fail{extra} |")
    fails = [r for r in records if r["status"] == "fail"]
    lines += ["", "## Failed checks (why)", ""]
    if fails:
        lines += ["| Stage | Test | Detail |", "|---|---|---|"]
        for r in fails:
            lines.append(f"| {r['stage']} | {r['test']} | {r['detail'] or ''} |")
    else:
        lines.append("None — all recorded checks passed (skips are not failures).")
    lines.append("")
    return lines


def render_and_verdict(results_dir: Path):
    """Return (markdown, exit_code). exit_code reflects phase 1 only."""
    records = load_records(results_dir)
    v1 = verdict(records, 1)
    v2 = verdict(records, 2)
    lines = build_header(records, results_dir)
    by_phase = defaultdict(list)
    for r in records:
        by_phase[r["phase"]].append(r)
    for phase in ("1", "2"):
        lines.append(f"## {PHASE_TITLES[phase]}")
        lines.append("")
        rows = by_phase.get(phase, [])
        if not rows:
            if phase == "2" and v1 == "fail":
                lines.append("SKIPPED (phase 1 failed)")
            else:
                lines.append("No records.")
            lines.append("")
            continue
        lines.append("| Stage | Test | Result | Measured | Threshold | Detail |")
        lines.append("|---|---|---|---|---|---|")
        for r in rows:
            lines.append(
                f"| {r['stage']} | {r['test']} | {r['status'].upper()} "
                f"| {r['measured'] or '—'} | {r['threshold'] or '—'} "
                f"| {r['detail'] or ''} |"
            )
        lines.append("")
    lines.append(f"**Phase 1: {v1.upper()}**")
    lines.append("")
    if v2 == "skip" and v1 == "fail":
        lines.append("**Phase 2: SKIPPED (phase 1 failed)**")
    else:
        lines.append(f"**Phase 2: {v2.upper()}**")
    if v2 == "fail":
        stages = sorted({r["stage"] for r in by_phase.get("2", []) if r["status"] == "fail"})
        lines.append("")
        lines.append(
            f"Phase 2 failed in: {', '.join(stages)} — hardware acceptance "
            "unaffected (independent verdict). Rerun `--tags tdx` after fixing "
            "the stack (or the pending gate inputs: telemetry/reference limits)."
        )
    md = "\n".join(lines) + "\n"
    return md, (0 if v1 != "fail" else 1)


def write_verdicts(results_dir: Path):
    """Write .phase1.verdict / .phase2.verdict marker files (stage gating)."""
    results_dir.mkdir(parents=True, exist_ok=True)
    records = load_records(results_dir)
    v1 = verdict(records, 1)
    v2 = verdict(records, 2)
    (results_dir / ".phase1.verdict").write_text(v1 + "\n")
    (results_dir / ".phase2.verdict").write_text(v2 + "\n")
    return v1, v2


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--results-dir", default=str(RESULTS_DIR))
    ap.add_argument("--report-path", "--out", dest="report_path",
                    default=str(REPORT))
    ap.add_argument("--verdicts-only", action="store_true",
                    help="write phase verdict markers and exit")
    args = ap.parse_args()
    results_dir = Path(args.results_dir)
    if args.verdicts_only:
        write_verdicts(results_dir)
        return 0
    md, rc = render_and_verdict(results_dir)
    Path(args.report_path).write_text(md)
    print(md, end="")
    return rc


if __name__ == "__main__":
    sys.exit(main())
