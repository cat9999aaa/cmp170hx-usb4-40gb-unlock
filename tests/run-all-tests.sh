#!/usr/bin/env bash
# Re-runnable offline test suite for CMP 170HX USB4-safe gpu-unlock (no root / no GPU writes).
# Usage: tests/run-all-tests.sh [patched_src_dir]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export GPU_UNLOCK_SRC="${1:-${GPU_UNLOCK_SRC:-/usr/src/gpu-unlock-3.0.0}}"

echo "=== [1/4] End-to-end extracted-source ASan/UBSan state-machine tests (GPU_UNLOCK_SRC=${GPU_UNLOCK_SRC}) ==="
echo "+ python3 ${HERE}/test-state-machine.py"
python3 "${HERE}/test-state-machine.py"

echo "=== [2/4] Semantic tamper-negative tests (26 cases) ==="
echo "+ python3 ${HERE}/test-semantic-negatives.py"
python3 "${HERE}/test-semantic-negatives.py"

echo "=== [3/4] Verify script synthetic boot-log gate tests (13 cases) ==="
echo "+ python3 ${HERE}/test-verify-gates.py"
python3 "${HERE}/test-verify-gates.py"

echo "=== [4/4] bwrap rollback fault-injection tests ==="
echo "+ bash ${HERE}/test-rollback-sandbox.sh"
bash "${HERE}/test-rollback-sandbox.sh"

echo "ALL_GPU_UNLOCK_TEST_SUITES_PASSED"
