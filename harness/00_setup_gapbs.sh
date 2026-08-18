#!/usr/bin/env bash
#
# 00_setup_gapbs.sh — Build the GAP Benchmark Suite (GAPBS) on the MEXT FAE lab box.
#
# GAPBS: BSD-licensed graph benchmark. Its random-access, pointer-chasing traversal
# over a large sparse graph is a strong, free proxy for EDA memory behavior
# (netlist / static-timing-graph traversal). Single 'make', deterministic, one
# scale knob for footprint.
#
# Target box: labhost  (EPYC 9655P, ~755GB DRAM, MEXT on /dev/nvme1n1)
# Assumes: direct internet access. Run as the 'amd' user (uses sudo for apt only).
#
# NOTE: This is FAE-lab tooling authored to accompany MEXT testing. It is NOT part
# of the official MEXT guides. Validate results with `free -g` / `mext_status.sh`.

set -euo pipefail

GAPBS_DIR="${GAPBS_DIR:-$HOME/gapbs}"
GAPBS_REPO="https://github.com/sbeamer/gapbs.git"

echo "==> Installing build prerequisites (g++, make, git, numactl, time)"
sudo apt-get update
sudo apt-get install -y build-essential git numactl time libomp-dev

echo "==> Cloning GAPBS into ${GAPBS_DIR}"
if [ ! -d "${GAPBS_DIR}/.git" ]; then
    git clone "${GAPBS_REPO}" "${GAPBS_DIR}"
else
    echo "    (already present; pulling latest)"
    git -C "${GAPBS_DIR}" pull --ff-only || true
fi

echo "==> Building GAPBS (OpenMP-enabled)"
cd "${GAPBS_DIR}"
make -j"$(nproc)"

echo "==> Build complete. Kernels available:"
ls -1 bfs pr cc bc sssp tc converter 2>/dev/null || true

cat <<EOF

==================================================================
GAPBS built at: ${GAPBS_DIR}

Kernels you'll use for MEXT testing:
  pr   - PageRank            (steady, whole-graph sweeps  -> heavy cold-page reuse)
  bfs  - Breadth-First       (bursty frontier expansion   -> good prediction test)
  cc   - Connected Comps     (whole-graph traversal)
  bc   - Betweenness         (most memory-intensive; closest to timing-graph work)

Next:
  ./01_preflight.sh                     # verify the box is in a valid state
  ./01b_calibrate_degree.sh 30 24 28 32 # size a graph to your target footprint
==================================================================
EOF
