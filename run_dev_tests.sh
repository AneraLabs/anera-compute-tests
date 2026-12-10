#!/bin/bash
# run_dev_tests.sh — run_tests.sh with the devgpu profile preloaded.
# Convenience wrapper for the RTX 3090 dev box: same as
#   ./run_tests.sh --profile devgpu --stages gpu_detect,system,storage,net,soak "$@"
# dcgm-diag and nccl-nvlink are excluded — DCGM/NCCL are unsupported on
# GeForce and would only produce honest-but-irrelevant FAIL records.
# All run_tests.sh flags still work and override profile values.
#
# Extra env you may want:
#   PUSHGATEWAY_URL=https://pushgateway.anera.cloud   # enable metric pushing
#   SCRAPER_IP=<collector>                            # enable iperf3
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$DIR/run_tests.sh" --profile devgpu --stages gpu_detect,system,storage,net,soak "$@"
