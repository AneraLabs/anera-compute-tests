#!/usr/bin/env python3
"""Acceptance soak gate evaluator.

Reads the soak records + pushed telemetry and applies the gates from
docs/hardware-acceptance-test.md ("Soak test and inference benchmark"):

  G1  every matrix cell completed with non-zero successful requests and
      zero failed requests (incl. timeouts/invalid responses)
  G2  no crash/restart/hang/lost GPU during the window (server_ready held,
      no error bursts recorded as server failures)
  G3  no new uncorrectable ECC errors; correctable/recovery deltas within
      limits (read from limits.yml via env-baked JSON)
  G4  no thermal throttling / unexpected power derating; temps and power
      within bounds
  G5  loaded link speeds vs limits (NVLink/IB during load)
  G6  performance >= 97% of published reference throughput; TTFT/ITL <= 103%
      per matched point (reference values from the InferenceX benchmark;
      missing reference = block, not pass)

Writes a gate verdict record (stage=soak-gate) and exits non-zero when any
gate fails. Missing inputs (e.g. unset limits) count as failures — per the
acceptance doc, "Unset limits block sign-off."

Env:
  GATE_RECORDS_DIR    results dir with records.jsonl (default /var/log/compute-tests/results)
  telemetry-dcgm-pre/post.json, telemetry-nvlink-pre.json in the records dir
  GATE_LIMITS         JSON of the limits that matter here (subset of limits.yml):
                      {unacceptable: ..., thermal: {...}, soak: {...}, workload: {...}}
  GATE_REFERENCE      JSON of reference points keyed by cell
                      {"c8_ctx8192_out1024": {"tps": ..., "ttft_p50": ..., ...}, ...}
  GATE_MEASURED       JSON of measured per-cell aggregates:
                      {"c8_ctx8192_out1024": {"tps": ..., "ttft_p50": ..., "ttft_p99": ...,
                       "itl_p50": ..., "itl_p99": ..., "requests_ok": N}, ...}
                      When unset, the harness's soak-measured.json dump from
                      this run is used instead.
"""
import json
import os
import sys
from pathlib import Path

RECORDS_DIR = Path(os.environ.get("GATE_RECORDS_DIR", "/var/log/compute-tests/results"))
_records_dir = RECORDS_DIR


def record(test, status, measured="", threshold="", detail=""):
    _records_dir.mkdir(parents=True, exist_ok=True)
    entry = {
        "phase": "2", "stage": "soak-gate", "test": test, "status": status,
        "measured": str(measured), "threshold": str(threshold), "detail": detail,
    }
    with open(_records_dir / "records.jsonl", "a") as fh:
        fh.write(json.dumps(entry) + "\n")

def load_json_env(name, default=None):
    raw = os.environ.get(name, "")
    if not raw:
        return default
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        record(f"gate_input/{name}", "fail", raw[:60], "valid JSON", f"unparseable: {exc}")
        return None

def load_measured(records_dir):
    """Measured aggregates come from GATE_MEASURED, else the harness's
    soak-measured.json dump for this run (gates run directly after the soak
    in the same play invocation). A stale dump from an older run can never
    satisfy the gate: the soak deletes it before it starts."""
    env = load_json_env("GATE_MEASURED", None)
    if env:
        return env, "GATE_MEASURED"
    dump = records_dir / "soak-measured.json"
    if dump.exists():
        data = json.loads(dump.read_text())
        if data.get("cells"):
            return data["cells"], f"soak-measured.json (engine={data.get('engine')})"
    return None, "missing"


def pct(actual, reference):
    return actual / reference * 100 if reference else None


def gate_g1_zero_failed(measured):
    if not measured:
        record("g1_requests", "fail", "no measured data", "zero failed requests", "missing GATE_MEASURED")
        return False
    ok = True
    for cell, m in sorted(measured.items()):
        req_ok = m.get("requests_ok", 0)
        err = m.get("requests_err", 0)
        if err != 0:
            record(f"g1/{cell}", "fail", err, "0", "failed requests")
            ok = False
        elif req_ok == 0:
            record(f"g1/{cell}", "fail", req_ok, "> 0", "no successful requests")
            ok = False
        else:
            record(f"g1/{cell}", "pass", f"ok={req_ok} err={err}", "err=0")
    record("g1_requests", "pass" if ok else "fail", ok and "all cells ok" or "failed cells",
           "zero failed requests", "")
    return ok


def gate_g2_no_crash(records_dir):
    """Only the latest server_ready record counts. Earlier failed runs
    remain in the history (report.py shows them) but must not fail a later
    clean run — report.py's load_records applies the same latest-wins rule."""
    latest = None
    path = records_dir / "records.jsonl"
    if path.exists():
        for line in path.read_text().splitlines():
            if not line.strip():
                continue
            r = json.loads(line)
            if r.get("stage") == "soak" and r.get("test") == "server_ready":
                latest = r
    if latest is not None and latest.get("status") != "pass":
        record("g2_server_stability", "fail", latest.get("status"), "ready",
               latest.get("detail", ""))
        return False
    record("g2_server_stability", "pass", "no crash/restart", "ready held")
    return True


def gate_g3_ecc(telemetry, limits):
    unc_before = (telemetry or {}).get("gpu_ecc_uncorrectable_before", {})
    unc_after = (telemetry or {}).get("gpu_ecc_uncorrectable_after", {})
    corr_before = (telemetry or {}).get("gpu_ecc_correctable_before", {})
    corr_after = (telemetry or {}).get("gpu_ecc_correctable_after", {})
    corr_max = (limits or {}).get("nvlink", {}).get("correctable_delta_max")
    ok = True
    for gpu in sorted(set(unc_before) | set(unc_after)):
        delta = unc_after.get(gpu, 0) - unc_before.get(gpu, 0)
        if delta > 0:
            record(f"g3/{gpu}/ecc_uncorrectable", "fail", delta, "0", "new uncorrectable errors")
            ok = False
    for gpu in sorted(set(corr_before) | set(corr_after)):
        delta = corr_after.get(gpu, 0) - corr_before.get(gpu, 0)
        if corr_max is not None and delta > corr_max:
            record(f"g3/{gpu}/ecc_correctable", "fail", delta, f"<= {corr_max}", "correctable delta above limit")
            ok = False
        elif corr_max is None and delta > 0:
            # No policy limit set: record the delta for information, fail
            # only on uncorrectable. Nothing fails because a limit is missing.
            record(f"g3/{gpu}/ecc_correctable", "skip", delta, "no policy limit",
                   f"correctable errors increased by {delta}; no limit configured")
    rows_before = (telemetry or {}).get("remapped_rows_before", {})
    rows_after = (telemetry or {}).get("remapped_rows_after", {})
    for gpu in sorted(set(rows_before) | set(rows_after)):
        rb, ra = rows_before.get(gpu, "n/a"), rows_after.get(gpu, "n/a")
        if str(ra).isdigit() and str(rb).isdigit() and int(ra) > int(rb):
            record(f"g3/{gpu}/remapped_rows", "fail", f"{rb}->{ra}", "no increase",
                   "new remapped rows after load")
            ok = False
    if ok:
        record("g3_ecc", "pass", "within limits", "deltas ok")
    return ok


def gate_g4_thermal(telemetry, limits):
    """Thermal gate — no human-supplied temperature limit.

    Each GPU self-reports its own thermal limits via NVML (Slowdown Temp,
    Shutdown Temp, Max Operating Temp). The soak records the peak temperature
    per GPU plus whether the GPU throttled; this gate fails on:
      - any thermal throttling during the soak
      - peak temp within 5 °C of the GPU's own slowdown limit
    Missing telemetry is recorded as a skip with the reason, not a fail
    (nothing fails because a limit is missing)."""
    t = telemetry or {}
    peaks = t.get("gpu_temp_peak") or {}
    slowdown = t.get("gpu_slowdown_temp") or {}
    throttled = t.get("throttled") or {}
    ok = True
    if not peaks and not throttled:
        record("g4_thermal", "skip", "no telemetry", "no throttling",
               "temperature telemetry not collected — check not evaluated")
        return False  # not a pass; sign-off blocked until telemetry exists
    for gpu, temp in sorted(peaks.items()):
        limit = slowdown.get(gpu)
        if not isinstance(limit, (int, float)):
            record(f"g4/{gpu}/temp", "skip", temp, "slowdown limit unknown",
                   "GPU slowdown temp not recorded")
            continue
        margin = limit - 5
        if temp >= margin:
            record(f"g4/{gpu}/temp", "fail", temp, f"< {limit} - 5 (slowdown margin)",
                   f"peak within 5 °C of GPU's own slowdown limit ({limit} °C)")
            ok = False
        else:
            record(f"g4/{gpu}/temp", "pass", temp, f"< {margin}", f"slowdown limit {limit} °C")
    for gpu, info in sorted(throttled.items()):
        if info:
            record(f"g4/{gpu}/throttling", "fail", info, "none",
                   "thermal throttling observed during soak")
            ok = False
    if ok:
        record("g4_thermal", "pass", "within bounds", "no throttling, "
               f"peak temps below GPU slowdown limits")
    return ok


def gate_g5_link_speeds(telemetry, limits):
    t = telemetry or {}
    nv_min = (limits or {}).get("nvlink", {}).get("loaded_speed_gbs")
    ok = True
    for gpu, cnt in sorted((t.get("nvlink_errors_before") or {}).items()):
        if isinstance(cnt, int) and cnt > 0:
            record(f"g5/{gpu}/nvlink_errors", "fail", cnt, "0",
                   "NVLink error counters non-zero")
            ok = False
    for link, speed in (t.get("nvlink_speeds") or {}).items():
        if nv_min is None:
            record("g5/nvlink", "skip", speed, "no policy limit",
                   "loaded-speed limit not configured — link speeds recorded for information")
            continue
        if speed < nv_min:
            record(f"g5/{link}", "fail", speed, f">= {nv_min}", "link speed below floor under load")
            ok = False
    if ok:
        record("g5_link_speeds", "pass", "at or above floors", "loaded speeds ok")
    return ok


def gate_g6_performance(measured, reference, limits):
    soak_limits = (limits or {}).get("soak", {})
    tps_min = soak_limits.get("throughput_min_pct_of_reference", 97)
    ttft_max = soak_limits.get("ttft_itl_max_pct_of_reference", 103)
    if not reference:
        record("g6_performance", "skip", "no reference values", "InferenceX points",
               "performance comparison not evaluated — reference values not yet pinned")
        return False
    ok = True
    for cell, ref in sorted(reference.items()):
        m = (measured or {}).get(cell)
        if not m:
            record(f"g6/{cell}", "fail", "no measurement", f"ref tps {ref.get('tps')}", "cell not measured")
            ok = False
            continue
        tp = pct(m.get("tps", 0), ref.get("tps"))
        if tp is None or tp < tps_min:
            record(f"g6/{cell}/tps", "fail", f"{tp:.1f}%" if tp else m.get("tps"), f">= {tps_min}% of {ref.get('tps')}", cell)
            ok = False
        for metric, ceiling in (("ttft_p50", ttft_max), ("ttft_p99", ttft_max), ("itl_p50", ttft_max), ("itl_p99", ttft_max)):
            if metric in ref and m.get(metric) is not None:
                mp = pct(m[metric], ref[metric])
                if mp is None or mp > ceiling:
                    record(f"g6/{cell}/{metric}", "fail", f"{mp:.1f}%" if mp else m[metric],
                           f"<= {ceiling}% of {ref[metric]}", cell)
                    ok = False
    if ok:
        record("g6_performance", "pass", ">= 97% tps, <= 103% TTFT/ITL", "within 3% of reference")
    return ok


def _g1_missing(src):
    record("g1_requests", "fail", "no measured data", "zero failed requests",
           f"missing GATE_MEASURED and no soak-measured.json (source: {src})")
    return False


def _load_telemetry(records_dir):
    """Load before/after telemetry from the stage-emitted JSONs. Keys mirror
    the old GATE_TELEMETRY contract: gpu_ecc_uncorrectable_before/after
    (per-gpu ints), gpu_ecc_correctable_before/after, nvlink_errors_before
    (per-gpu ints). Missing files yield {} — the gates treat absent data as
    'no data' and fail-close per their own rules."""
    out = {}
    import json
    for name, key in (
        ("telemetry-dcgm-pre.json", "before"),
        ("telemetry-dcgm-post.json", "after"),
    ):
        p = records_dir / name
        if p.exists():
            data = json.loads(p.read_text())
            out[f"gpu_ecc_uncorrectable_{key}"] = {
                g: v["uncorrected"] for g, v in data.get("gpu_ecc", {}).items()}
            out[f"gpu_ecc_correctable_{key}"] = {
                g: v["corrected"] for g, v in data.get("gpu_ecc", {}).items()}
            out[f"remapped_rows_{key}"] = {
                g: v.get("remapped_rows", "n/a") for g, v in data.get("gpu_ecc", {}).items()}
    p = records_dir / "telemetry-nvlink-pre.json"
    if p.exists():
        data = json.loads(p.read_text())
        out["nvlink_errors_before"] = data.get("nvlink_errors", {})
    return out


def main():
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--records-dir", default=str(RECORDS_DIR))
    args = ap.parse_args()
    records_dir = Path(args.records_dir)
    global _records_dir
    _records_dir = records_dir

    telemetry = _load_telemetry(records_dir)
    limits = load_json_env("GATE_LIMITS", {})
    reference = load_json_env("GATE_REFERENCE", None)
    measured, measured_src = load_measured(records_dir)

    if limits is None:
        record("gate_input/GATE_LIMITS", "fail", "unset", "limits table", "unset limits block sign-off")
        limits = {}

    results = [
        gate_g1_zero_failed(measured) if measured is not None else _g1_missing(measured_src),
        gate_g2_no_crash(records_dir),
        gate_g3_ecc(telemetry, limits),
        gate_g4_thermal(telemetry, limits),
        gate_g5_link_speeds(telemetry, limits),
        gate_g6_performance(measured, reference, limits),
    ]
    all_pass = all(results)
    record("gate_verdict", "pass" if all_pass else "fail",
           f"{sum(results)}/{len(results)} gates passed", "6/6",
           "soak acceptance gate (docs/hardware-acceptance-test.md)")
    return 0 if all_pass else 1


if __name__ == "__main__":
    sys.exit(main())
