#!/usr/bin/env bash
# Reproduction for issue #620:
#   "Rex provider never available: requires REX_SESSION, which Rex no longer sets"
#   https://github.com/coder/claudecode.nvim/issues/620
#
# Rex 1.0 sets REX_BLOCK and REX_SERVER in a new terminal, but no longer REX_SESSION. This script runs
# scripts/repro_issue_620.lua twice in headless Neovim, with provider "rex":
#
#   control: with the environment as it is (REX_SESSION set, if this Rex still sets it)
#   bug:     with REX_SESSION removed, as a Rex 1.0 terminal starts Neovim
#
# Each run opens `sleep 60` as the Claude command, without focus, checks with Rex whether a block opened beside this
# terminal's block, and closes it again. Run it from the repo root, in a Rex terminal:
#   scripts/repro_issue_620.sh
#   NVIM=/path/to/nvim scripts/repro_issue_620.sh
#
# Exit code: 1 if #620 reproduces (no Rex block without REX_SESSION), 0 if both runs open a Rex block,
# 2 if it cannot run here.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LUA="$SCRIPT_DIR/repro_issue_620.lua"
NVIM="${NVIM:-nvim}"

if [ -z "${REX_BLOCK:-}" ]; then
  echo "ERROR: REX_BLOCK is not set: run this in a Rex terminal" >&2
  exit 2
fi
if ! command -v rex >/dev/null 2>&1 || ! command -v "$NVIM" >/dev/null 2>&1; then
  echo "ERROR: rex and nvim must be on PATH (set NVIM=/path/to/nvim)" >&2
  exit 2
fi

run() {
  "$@" "$NVIM" --headless -u NONE -l "$LUA" 2>&1 | tr -d '\r'
  local code="${PIPESTATUS[0]}"
  echo
  return "$code"
}

echo "# issue #620 reproduction"
echo "# nvim: $("$NVIM" --version | head -1)"
echo

status=0
if [ -n "${REX_SESSION:-}" ]; then
  echo "== control: REX_SESSION set =="
  run env
  echo "exit: $?"
  echo
else
  echo "== control skipped: this terminal has no REX_SESSION =="
  echo
fi

echo "== bug: REX_SESSION unset, as Rex 1.0 starts a terminal =="
run env -u REX_SESSION
bug=$?
echo "exit: $bug"
echo

if [ "$bug" -ne 0 ]; then
  echo "REPRODUCED: without REX_SESSION the rex provider opens no Rex block"
  status=1
else
  echo "NOT REPRODUCED: the rex provider opens a Rex block from REX_BLOCK alone"
fi
exit "$status"
