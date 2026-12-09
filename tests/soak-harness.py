#!/usr/bin/env python3
"""Acceptance soak harness: OpenAI-compatible serving endpoint, streaming.

Works against any engine exposing an OpenAI-compatible chat API (SGLang or
vLLM — the engine is the serving role's choice, this harness is agnostic).

Streaming semantics per docs/hardware-acceptance-test.md:
  - TTFT = time to FIRST STREAMED token (not whole-request latency)
  - ITL  = inter-token latency (streamed deltas, p50/p99 per matrix cell)
  - output tokens/s and RPS from streamed completion_token counts

Gates (checked in soak-gate.py against the records this writes):
  zero failed requests (incl. timeouts/invalid responses) per matrix cell;
  no crash/restart of the server during the window.

Env:
  SOAK_URL               base URL (default http://127.0.0.1:30000 — SGLang)
  SOAK_MODEL             model id (required)
  SOAK_HOURS             window length (float, default 12)
  SOAK_WARMUP_MIN        warm-up minutes before the timed window (default 30)
  SOAK_MATRIX            JSON list of cells: [{"conc": C, "ctx": T, "out": O}, ...]
                         (pending Konrad's exact InferenceX matrix; a default
                         coarse matrix is used when unset)
  SOAK_ENGINE            label recorded in evidence ("sglang"/"vllm")
  SOAK_PHASE             phase for records ("1" dev bare-metal, "2" prod in-VM)
  RESULTS_DIR            records dir (default /var/log/compute-tests/results)
  PUSHGATEWAY_URL        optional
  SOAK_MAX_TOKENS_CAP    safety cap on per-cell output length (default 4096)

Record keys: <phase>, stage=soak, test=<cell>/request_errors etc. — same
schema as the shell stages (report.py consumes it unchanged).
"""
import json
import os
import shutil
import subprocess
import signal
import threading
import time
from collections import defaultdict
from pathlib import Path
from urllib.parse import urlsplit

import requests

SOAK_URL = os.environ.get("SOAK_URL", "http://127.0.0.1:30000")
MODEL = os.environ.get("SOAK_MODEL", "")
TP = int(os.environ.get("SOAK_TP", "1"))
HOURS = float(os.environ.get("SOAK_HOURS", "12"))
WARMUP_MIN = float(os.environ.get("SOAK_WARMUP_MIN", "30"))
MATRIX = json.loads(os.environ.get("SOAK_MATRIX", "[]") or "[]")
ENGINE = os.environ.get("SOAK_ENGINE", "sglang")
PHASE = os.environ.get("SOAK_PHASE", "2")
RESULTS_DIR = Path(os.environ.get("RESULTS_DIR", "/var/log/compute-tests/results"))
PUSHGATEWAY_URL = os.environ.get("PUSHGATEWAY_URL", "")
TOKENS_CAP = int(os.environ.get("SOAK_MAX_TOKENS_CAP", "4096"))
INSTANCE = os.uname().nodename.split(".")[0]
RUN_ID = os.environ.get("BURNIN_RUN_ID", "adhoc")



def gpu_load_sampler(stop_event, interval=15):
    """Sample nvidia-smi utilization.gpu + power.draw every `interval` s and
    push gpu_util_pct / gpu_power_watts for the dashboard's load panels.
    Daemon thread: exits with the process; a missing nvidia-smi (e.g. in-VM
    without passthrough) just ends the sampling, never the soak."""
    if not shutil.which("nvidia-smi"):
        return
    while not stop_event.is_set():
        try:
            out = subprocess.run(
                ["nvidia-smi", "--query-gpu=index,utilization.gpu,power.draw",
                 "--format=csv,noheader,nounits"],
                capture_output=True, text=True, timeout=10,
            ).stdout
            series = []
            for line in out.splitlines():
                if line.count(",") < 2:
                    continue
                idx, util, watts = [f.strip() for f in line.split(",", 2)]
                if not util.replace(".", "", 1).isdigit():
                    continue
                series.append(("gpu_util_pct", float(util), {"gpu": idx}))
                if watts.replace(".", "", 1).isdigit():
                    series.append(("gpu_power_watts", float(watts), {"gpu": idx}))
            push_many(series)
        except Exception as exc:
            print(f"gpu sampler: {exc}", file=sys.stderr)
        stop_event.wait(interval)


def start_gpu_sampler():
    stop = threading.Event()
    t = threading.Thread(target=gpu_load_sampler, args=(stop,), daemon=True)
    t.start()
    return stop



if not MATRIX:
    # Coarse default matrix (pending Konrad's InferenceX cells): 4 concurrency
    # levels x 3 context lengths x 2 output lengths.
    for c in (1, 8, 32, 64):
        for ctx in (1024, 8192, 32768):
            for out in (256, 1024):
                MATRIX.append({"conc": c, "ctx": ctx, "out": out})


def record(test, status, measured="", threshold="", detail=""):
    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    entry = {
        "phase": PHASE, "stage": "soak", "test": test, "status": status,
        "measured": str(measured), "threshold": str(threshold), "detail": detail,
    }
    with open(RESULTS_DIR / "records.jsonl", "a") as fh:
        fh.write(json.dumps(entry) + "\n")


def push_many(series):
    """One PUT per group with ALL families for that group in the body.
    A PUT replaces the whole group — pushing families sequentially to the
    same group leaves only the last one alive (observed: per-cell TTFT/ITL
    p99s wiped by the later soak_tps push; only soak_tps survived)."""
    if not PUSHGATEWAY_URL or not series:
        return
    by_group = {}
    for name, value, labels in series:
        all_labels = dict(labels or {})
        all_labels["run"] = RUN_ID
        label_str = ",".join(f'{k}="{v}"' for k, v in all_labels.items())
        body = f"{name}{{{label_str}}} {value}\n"
        if "cell" in all_labels:
            group = f"/run/{RUN_ID}/cell/{all_labels['cell']}"
        else:
            group = f"/run/{RUN_ID}/single/{name}"
        by_group.setdefault(group, []).append(body)
    for group, bodies in by_group.items():
        try:
            requests.put(
                f"{PUSHGATEWAY_URL}/metrics/job/burnin/instance/{INSTANCE}{group}",
                data="".join(bodies).encode(), timeout=10,
            )
        except requests.RequestException as exc:
            print(f"push failed ({group}): {exc}", file=sys.stderr)


def push(name, value, labels=None):
    """Single-series convenience wrapper over push_many."""
    push_many([(name, value, labels)])


import sys  # noqa: E402  (after env parsing; requests is the hard dep)


def push_stage(stage, state):
    if not PUSHGATEWAY_URL:
        return
    code = {"passed": 1, "starting": 2, "failed": 3}.get(state, 2)
    try:
        requests.put(
            f"{PUSHGATEWAY_URL}/metrics/job/burnin/instance/{INSTANCE}/stage/{stage}",
            data=f'burnin_stage_result{{stage="{stage}",status="{state}"}} 1\n',
            timeout=10,
        )
        requests.put(
            f"{PUSHGATEWAY_URL}/metrics/job/burnin/instance/{INSTANCE}/st/{stage}",
            data=f'burnin_stage_state{{stage="{stage}",run="{RUN_ID}"}} {code}\n',
            timeout=10,
        )
    except requests.RequestException as exc:
        print(f"push failed: {exc}", file=sys.stderr)


def cell_key(cell):
    return f"c{cell['conc']}_ctx{cell['ctx']}_out{cell['out']}"


def wait_ready(deadline_ts):
    """Poll /v1/models until the server serves SOAK_MODEL.

    Every poll outcome is recorded — a server_ready failure must be
    explainable, not just asserted.
    """
    polls = 0
    last_seen = "no successful response"
    while time.monotonic() < deadline_ts:
        polls += 1
        try:
            r = requests.get(f"{SOAK_URL}/v1/models", timeout=5)
            ids = {m.get("id") for m in r.json().get("data", [])}
            last_seen = f"rc={r.status_code} ids={sorted(ids)}"
            if MODEL in ids:
                record("server_ready_polls", "pass", polls, ">0",
                       f"ready after {polls} polls; last: {last_seen}")
                return True
        except requests.RequestException as exc:
            last_seen = f"{type(exc).__name__}: {exc}"[:120]
        except ValueError as exc:
            last_seen = f"bad JSON: {exc}"[:120]
        time.sleep(10)
    record("server_ready_polls", "fail", polls, ">0", last_seen)
    return False


def one_request_streaming(prompt, out_tokens, conc_slot):
    """One streamed chat completion. Returns dict with ttft_ms, itls, tokens, error."""
    start = time.monotonic()
    ttft_ms = None
    itls = []
    tokens = 0
    try:
        with requests.post(
            f"{SOAK_URL}/v1/chat/completions",
            json={
                "messages": [{"role": "user", "content": prompt}],
                "max_tokens": out_tokens,
                "temperature": 0,
                "stream": True,
            },
            stream=True,
            timeout=1800,
        ) as resp:
            resp.raise_for_status()
            prev = None
            for line in resp.iter_lines():
                if not line:
                    continue
                if not line.startswith(b"data: "):
                    continue
                payload = line[len(b"data: "):]
                if payload == b"[DONE]":
                    break
                chunk = json.loads(payload)
                delta = chunk.get("choices", [{}])[0].get("delta", {})
                if delta.get("content"):
                    now = time.monotonic()
                    if ttft_ms is None:
                        ttft_ms = (now - start) * 1000
                    elif prev is not None:
                        itls.append((now - prev) * 1000)
                    prev = now
                    tokens += 1
        return {"ttft_ms": ttft_ms, "itls": itls, "tokens": tokens, "error": None}
    except Exception as exc:
        return {"ttft_ms": None, "itls": [], "tokens": 0, "error": str(exc)[:200]}


def run_cell(cell, deadline_ts, cell_end=None):
    """Run one matrix cell until its slice of the window closes."""
    from concurrent.futures import ThreadPoolExecutor

    key = cell_key(cell)
    prompt_words = ["the", "quick", "brown", "fox", "jumps", "over", "the",
                    "lazy", "dog"] * (cell["ctx"] * 3 // 4 // 9 + 1)
    prompt = " ".join(prompt_words[: max(cell["ctx"] * 3 // 4, 8)])  # ~0.75 tok/word
    errors = 0
    ttfts, itls, tpss = [], [], []
    rounds = 0
    deadline = min(deadline_ts, cell_end) if cell_end is not None else deadline_ts
    while time.monotonic() < deadline:
        round_start = time.monotonic()
        with ThreadPoolExecutor(max_workers=cell["conc"]) as pool:
            futures = [pool.submit(one_request_streaming, prompt,
                                   min(cell["out"], TOKENS_CAP), i)
                       for i in range(cell["conc"])]
            results = [f.result() for f in futures]
        cell_err = sum(1 for r in results if r["error"])
        if cell_err:
            errors += cell_err
            record(f"{key}/request_errors", "fail", cell_err, "0",
                   f"round {rounds}: {results[0]['error'] if cell_err else ''}")
            continue
        wall = max(time.monotonic() - round_start, 1e-9)
        tokens_round = sum(r["tokens"] for r in results)
        for r in results:
            if r["ttft_ms"] is not None:
                ttfts.append(r["ttft_ms"])
            itls.extend(r["itls"])
        tps = tokens_round / wall
        tpss.append(tps)
        push_many([("soak_tps", round(tps, 3), {"cell": key})])
    return {"key": key, "errors": errors, "ttfts": ttfts, "itls": itls, "tpss": tpss}



def main():
    import sys

    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    # A previous run's measured dump must never satisfy this run's gates.
    stale = RESULTS_DIR / "soak-measured.json"
    if stale.exists():
        stale.unlink()
    push_stage("soak", "starting")
    # The label must name the binary that actually serves. Resolution order
    # matches the launcher below (vllm first — the dev box has vllm only):
    # a SOAK_ENGINE override is honored when set; otherwise the binary found
    # on PATH; otherwise "unknown" (never assert an engine we didn't verify).
    found = shutil.which("vllm") or shutil.which("sglang")
    ENGINE = os.environ.get("SOAK_ENGINE", "").strip() or \
        ("vllm" if shutil.which("vllm") else "sglang" if shutil.which("sglang") else "") \
        or "unknown"
    if not found and not MODEL:
        record("engine_present", "fail", "", "present", "no serving engine and no SOAK_MODEL")
        push_stage("soak", "failed")
        return 1

    start = time.monotonic()
    warmup_end = start + WARMUP_MIN * 60
    window_end = warmup_end + HOURS * 3600

    # If no server is already reachable at SOAK_URL, start one ourselves
    # (engine-agnostic: vllm serve or sglang serve, whichever binary exists).
    port = urlsplit(SOAK_URL).port or (443 if urlsplit(SOAK_URL).scheme == "https" else 80)
    proc = None
    try:
        requests.get(f"{SOAK_URL}/v1/models", timeout=3)
        server_up = True
    except requests.RequestException:
        server_up = False
    if not server_up:
        engine_bin = shutil.which("vllm") or shutil.which("sglang")
        if not engine_bin:
            record("server_ready", "fail", "", "ready", "no server at SOAK_URL and no engine binary to launch")
            push_stage("soak", "failed")
            return 1
        serve_args = [engine_bin, "serve", MODEL, "--host", "0.0.0.0", "--port", str(port)]
        if engine_bin.endswith("vllm"):
            serve_args += ["--tensor-parallel-size", str(TP)]
        else:
            serve_args += ["--tp-size", str(TP)]
        LOG_DIR = os.environ.get("BENCH_LOG_DIR", "/var/log/compute-tests")
        os.makedirs(LOG_DIR, exist_ok=True)
        # vLLM keeps a model lock in /tmp; a leftover from a run under a
        # different user (root vs provision user — the async wrapper loses
        # become) makes the engine init fail with PermissionError. Remove it
        # if no vLLM process is alive to hold it.
        if engine_bin.endswith("vllm"):
            try:
                import glob
                alive = subprocess.run(["pgrep", "-f", "vllm serve"],
                                       capture_output=True).returncode == 0
                for lock in glob.glob(f"/tmp/*{MODEL.replace('/', '-')}.lock"):
                    if not alive:
                        os.remove(lock)
                        print(f"removed stale engine lock {lock}", file=sys.stderr)
            except OSError as exc:
                print(f"lock cleanup skipped: {exc}", file=sys.stderr)
        proc = subprocess.Popen(
            serve_args,
            stdout=open(os.path.join(LOG_DIR, "soak-serve.log"), "a"),
            stderr=subprocess.STDOUT,
            preexec_fn=os.setsid,
        )
        print(f"launched {' '.join(serve_args)} pid={proc.pid}", file=sys.stderr)

    try:
        if not wait_ready(warmup_end):
            record("server_ready", "fail", "", "ready", f"{ENGINE} server not ready in warmup window")
            push_stage("soak", "failed")
            return 1
        record("server_ready", "pass", ENGINE, "ready", SOAK_URL)

        # GSM8K accuracy eval (draft check #11): pre slot, while the server
        # is ours and alive. Runs accuracy-check.py; a nonzero exit does NOT
        # abort the soak — the eval records its own pass/fail. Threshold is
        # limits-sourced (ACCURACY_THRESHOLD); dev profiles override via
        # accuracy_threshold_override (host var) — dev 0.5B models can't hit
        # the 0.93 prod floor, and the dev run proves the pipeline.
        accuracy_threshold = os.environ.get("ACCURACY_THRESHOLD_DEV") or \
            os.environ.get("ACCURACY_THRESHOLD", "0.93")
        accuracy_env = {**os.environ, "ACCURACY_SLOT": "pre",
                        "ACCURACY_THRESHOLD": accuracy_threshold}
        subprocess.run([sys.executable, str(Path(__file__).parent / "accuracy-check.py")],
                       env=accuracy_env, capture_output=True, text=True, timeout=1800)

        # GPU load sampling for the dashboard (utilization + power draw).
        sampler_stop = start_gpu_sampler()
        # Warm-up: untimed traffic so clocks/caches settle before the timed window.
        warm_prompt = "warm up " * 64
        warm_end_monotonic = warmup_end
        while time.monotonic() < warm_end_monotonic - 30:
            try:
                one_request_streaming(warm_prompt, 64, 0)
            except Exception:
                pass
            time.sleep(5)
        time.sleep(max(0, warm_end_monotonic - time.monotonic()))

        # Equal wall-clock slices: each cell gets window/n; no cell starves
        # the matrix (the old code gave cell 0 the entire window).
        slice_s = max((window_end - time.monotonic()) / len(MATRIX), 1)
        stats = {}
        for cell in MATRIX:
            if time.monotonic() >= window_end:
                break
            stats[cell_key(cell)] = run_cell(cell, window_end,
                                             time.monotonic() + slice_s)

        measured = {}
        for key, s in stats.items():
            ttfts = sorted(s["ttfts"])
            itls = sorted(s["itls"])
            ok_req = len(s["ttfts"])
            measured[key] = {
                "requests_ok": ok_req,
                "requests_err": s["errors"],
                "tps": round(sum(s["tpss"]) / len(s["tpss"]), 3) if s["tpss"] else None,
                "ttft_p50": round(ttfts[len(ttfts) // 2], 1) if ttfts else None,
                "ttft_p99": round(ttfts[min(int(len(ttfts) * 0.99) - 1, len(ttfts) - 1)], 1) if ttfts else None,
                "itl_p50": round(itls[len(itls) // 2], 1) if itls else None,
                "itl_p99": round(itls[min(int(len(itls) * 0.99) - 1, len(itls) - 1)], 1) if itls else None,
            }
            m = measured[key]
            record(f"{key}/summary", "pass" if m["requests_err"] == 0 and ok_req > 0 else "fail",
                   f"ok={ok_req} err={m['requests_err']}", "err=0, ok>0",
                   f"tps={m['tps']} ttft_p50={m['ttft_p50']} itl_p50={m['itl_p50']}")
        (RESULTS_DIR / "soak-measured.json").write_text(
            json.dumps({"engine": ENGINE, "phase": PHASE, "cells": measured}))

        total_err = sum(s["errors"] for s in stats.values())
        record("soak_totals", "pass" if total_err == 0 else "fail",
               total_err, "0", f"engine={ENGINE} cells={len(stats)}")
        push("soak_totals", total_err)

        series = []
        for key, s in stats.items():
            if s["ttfts"]:
                ttfts = sorted(s["ttfts"])
                series.append(("soak_ttft_ms_p50", round(ttfts[len(ttfts)//2], 1), {"cell": key}))
                series.append(("soak_ttft_ms_p99", round(ttfts[min(int(len(ttfts)*0.99)-1, len(ttfts)-1)], 1), {"cell": key}))
            if s["itls"]:
                itls = sorted(s["itls"])
                series.append(("soak_itl_ms_p50", round(itls[len(itls)//2], 1), {"cell": key}))
                series.append(("soak_itl_ms_p99", round(itls[min(int(len(itls)*0.99)-1, len(itls)-1)], 1), {"cell": key}))
            if s["tpss"]:
                series.append(("soak_tps", round(sum(s["tpss"])/len(s["tpss"]), 3), {"cell": key}))
        push_many(series)

        # Post-soak accuracy slot: still inside the try, server alive.
        subprocess.run([sys.executable, str(Path(__file__).parent / "accuracy-check.py")],
                       env={**os.environ, "ACCURACY_SLOT": "post",
                            "ACCURACY_THRESHOLD": accuracy_threshold},
                       capture_output=True, text=True, timeout=1800)

        push_stage("soak", "passed" if total_err == 0 else "failed")
        return 1 if total_err else 0
    finally:
        # Shut down a server we launched ourselves (one we found running is
        # left alone — it isn't ours).
        if proc is not None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=30)
            except (ProcessLookupError, subprocess.TimeoutExpired):
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


if __name__ == "__main__":
    sys.exit(main())
