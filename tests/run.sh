#!/usr/bin/env bash
# Run the NeoPyfold test suite in headless Neovim.
#
#   tests/run.sh            # correctness tests
#   tests/run.sh --bench    # correctness tests + benchmark
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NVIM="${NVIM:-nvim}"

run_lua() {
  "$NVIM" --headless -u NONE \
    --cmd "set rtp^=$ROOT" \
    --cmd 'filetype plugin on' \
    --cmd 'lua require("neopyfold").setup()' \
    -c "luafile $1" -c 'qa!'
}

run_lua "$ROOT/tests/levels.lua"
run_lua "$ROOT/tests/integration.lua"
run_lua "$ROOT/tests/windows.lua"
run_lua "$ROOT/tests/incremental.lua"

if [[ "${1:-}" == "--bench" ]]; then
  run_lua "$ROOT/tests/benchmark.lua"
fi

echo "All tests passed."
