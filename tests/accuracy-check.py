#!/usr/bin/env python3
"""GSM8K accuracy eval against the running soak server (draft check #11).

Slots: pre (after server_ready, before the timed window) and post (after the
timed window). 5-shot prompts, last-integer extraction, accuracy >= threshold
else fail. GSM8K test split cached under RESULTS_DIR/gsm8k/.
Env:
  SOAK_URL               base URL of the served model
  SOAK_MODEL              served model id
  ACCURACY_SLOT          "pre" | "post"
  ACCURACY_SAMPLES       number of test examples (default 200)
  ACCURACY_THRESHOLD     min accuracy (default 0.93)
  ACCURACY_CONCURRENCY   parallel eval requests (default 8)
  RESULTS_DIR, PUSHGATEWAY_URL, BURNIN_RUN_ID
"""
import json
import os
import re
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import requests

RESULTS_DIR = Path(os.environ.get("RESULTS_DIR", "/var/log/compute-tests/results"))

FEWSHOT = (
    "Q: Natalia sold clips to 48 of her friends in April, and then she sold "
    "half as many clips in May. How many clips did Natalia sell altogether in "
    "April and May?\nA: 72\n\n"
    "Q: Weng earns $12 an hour for babysitting. Yesterday, she just did "
    "50 minutes of babysitting. How much did she earn?\nA: 10\n\n"
    "Q: A robe takes 2 bolts of blue fiber and half that much white fiber. "
    "How many bolts in total does it take?\nA: 3\n\n"
    "Q: Betty is saving money for a new wallet which costs $100. Betty has "
    "only half of the money she needs. Her parents decided to give her $15 "
    "for that purpose, and her grandparents twice as much as her parents. "
    "How much more money does Betty need to buy the wallet?\nA: 5\n\n"
    "Q: James writes a 3-page letter to 2 different friends twice a week. "
    "How many pages does he write a month?\nA: 48\n\n"
)


def record(test, status, measured="", threshold="", detail=""):
    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    entry = {"phase": "1", "stage": "accuracy", "test": test,
             "status": status, "measured": str(measured),
             "threshold": str(threshold), "detail": detail}
    with open(RESULTS_DIR / "records.jsonl", "a") as fh:
        fh.write(json.dumps(entry) + "\n")


def load_gsm8k():
    cache = RESULTS_DIR / "gsm8k" / "test.jsonl"
    if not cache.exists() or cache.stat().st_size < 1000:
        cache.parent.mkdir(parents=True, exist_ok=True)
        url = ("https://raw.githubusercontent.com/openai/grade-school-math/"
               "master/grade_school_math/data/test.jsonl")
        data = requests.get(url, timeout=60)
        data.raise_for_status()
        cache.write_bytes(data.content)
    return [json.loads(l) for l in cache.read_text().splitlines()]


def last_int(text):
    m = re.findall(r"-?\d+", text.replace(",", ""))
    return int(m[-1]) if m else None


def one(item):
    q = FEWSHOT + "Q: " + item["question"] + "\nA:"
    try:
        r = requests.post(f"{os.environ.get('SOAK_URL', 'http://127.0.0.1:30000')}/v1/completions",
                          timeout=300, json={
                              "model": os.environ.get("SOAK_MODEL", ""),
                              "prompt": q,
                              "max_tokens": 256,
                              "temperature": 0,
                          })
        r.raise_for_status()
        text = r.json()["choices"][0]["text"]
        gold = int(item["answer"].split("####")[-1].strip().replace(",", ""))
        return last_int(text) == gold
    except Exception:
        return False


def main():
    slot = os.environ.get("ACCURACY_SLOT", "pre")
    samples = int(os.environ.get("ACCURACY_SAMPLES", "200"))
    threshold = float(os.environ.get("ACCURACY_THRESHOLD", "0.93"))
    conc = int(os.environ.get("ACCURACY_CONCURRENCY", "8"))
    run_id = os.environ.get("BURNIN_RUN_ID", "adhoc")
    pushgateway_url = os.environ.get("PUSHGATEWAY_URL", "")

    try:
        items = load_gsm8k()[:samples]
    except Exception as exc:
        record(f"accuracy_{slot}", "fail", "dataset fetch failed", f">= {threshold}",
               f"could not load GSM8K: {exc}")
        return 1
    t0 = time.monotonic()
    with ThreadPoolExecutor(max_workers=conc) as pool:
        results = list(pool.map(one, items))
    correct = sum(1 for r in results if r)
    rate = correct / len(items) if items else 0.0
    ok = rate >= threshold
    record(f"accuracy_{slot}", "pass" if ok else "fail",
           f"{rate:.3f} ({correct}/{len(items)})", f">= {threshold}",
           f"took {time.monotonic()-t0:.0f}s")
    raw = RESULTS_DIR / f"raw-accuracy-{slot}.txt"
    lines_out = [f"slot={slot} threshold={threshold} samples={len(items)}",
                 f"correct={correct} rate={rate:.3f}"]
    lines_out += [f"{i}\tok={ok_i}" for i, ok_i in enumerate(results)]
    raw.write_text("\n".join(lines_out) + "\n")
    if pushgateway_url:
        try:
            base = (f"{pushgateway_url}/metrics/job/burnin/instance/"
                    f"{os.uname().nodename.split('.')[0]}/run/{run_id}")
            requests.put(f"{base}/accuracy/{slot}",
                         data=f'gsm8k_accuracy{{slot="{slot}",run="{run_id}"}} {rate:.3f}\n',
                         timeout=10)
            requests.put(f"{base}/st/accuracy",
                         data=f'burnin_stage_state{{stage="accuracy",run="{run_id}"}} '
                              f'{1 if ok else 3}\n',
                         timeout=10)
        except Exception:
            pass
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
