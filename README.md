# anera-compute-tests

Hardware acceptance and soak test suite for GPU bare-metal nodes (developed
against Lenovo SR680a V4 / 8× B300; the GPU-detect and soak stages run on any
CUDA node — a single-GPU GeForce works for the soak path).

These are the scripts Anera runs on every delivered node before handover.
They are env-configured: every endpoint, model and threshold comes from
environment variables (no embedded infrastructure).

## Layout

```
tests/        stage scripts — one per acceptance check, plus the soak
lib/          lib.sh — shared record/push/stage-status helpers
reporting/    report.py (per-node report), evidence.py (evidence pack),
              final-report.py (cross-node consolidated report)
```

## What is tested

| Stage | Check |
|---|---|
| `gpu-detect` | GPU count, per-GPU memory floor, MIG mode off |
| `system` | bare metal (no hypervisor), boot kernel log clean (GPU Xid, uncorrectable PCIe AER, machine check, thermal trip) |
| `dcgm-diag` | NVIDIA DCGM level-4 diagnostics, per-GPU ECC counters before/after |
| `nccl-nvlink` | NVLink link count, error counters, NCCL all-reduce busbw at 8 GiB |
| `storage` | NVMe present/mounted, SMART health, wear %, media errors, critical warnings |
| `net` | InfiniBand HCA loopback bandwidth, iperf3 throughput to the collector |
| `soak` | OpenAI-compatible serving soak: streaming TTFT/ITL/tokens-per-second across a concurrency × context × output-length matrix, GSM8K accuracy before/after, GPU utilization + power sampling |
| `soak-gate` | acceptance gates over the records: zero failed requests, server stability, ECC deltas, thermal bounds, link speeds, performance vs reference |
| `tdx-vm` | TDX host enablement, trust-domain guest boot, CC mode, GPU vBIOS floor, in-guest soak |
| `cleanup` | removes test artifacts (model caches, test services, scratch files) |

## Records and reports

Every check appends a JSON line to `results/records.jsonl`:
`{"phase", "stage", "test", "status": pass|fail|skip, "measured", "threshold", "detail"}`.
`report.py` renders these into a per-node report: a verdict header
(per-phase pass/fail counts, failed checks with the reason), then one row per
check. `final-report.py` consolidates several nodes' runs into a single
cross-node report. `evidence.py` assembles an evidence pack: node identity,
GPU/drive/NIC inventory, software versions, and raw stage outputs.

## Running

The stages are plain scripts driven by environment variables — they run
standalone or under any orchestrator. Typical invocation of the soak:

```bash
export SOAK_URL=http://127.0.0.1:30000        # serving endpoint
export SOAK_MODEL=<model id>                  # e.g. openai/gsm8k-compatible model
export SOAK_HOURS=12                          # timed window
export SOAK_WARMUP_MIN=30                     # warmup before the timed window
export SOAK_MATRIX='[{"conc":1,"ctx":1024,"out":256}, ...]'
export PUSHGATEWAY_URL=https://your-pushgateway.example.com   # optional
/opt/compute-tests/soak-harness.py
```

Stage env contracts are documented in each script's header. Records land in
`/var/log/compute-tests/results/`; reports are rendered with:

```bash
reporting/report.py --results-dir /var/log/compute-tests/results
reporting/final-report.py --reports-dir <dir-of-run-artifacts>
```

## Notes

- The serving engine is engine-agnostic: any OpenAI-compatible endpoint
  (vLLM, SGLang, ...). The harness starts one when none is reachable.
- Unset limits fail the gates by design ("unset limits block sign-off") —
  numeric thresholds are policy inputs, not hardcoded.
- `results/records.jsonl` accumulates across runs; reports apply
  latest-record-wins per check.
