#!/usr/bin/env bash
# Runs the symbolic checks in test/symbolic with Halmos. Installs Halmos into .venv-halmos on first run.
#
#   script/halmos.sh                     # every check (invariant 1 takes several minutes)
#   script/halmos.sh --function check_15 # one of them
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v halmos >/dev/null; then
  [ -x .venv-halmos/bin/halmos ] || { python3 -m venv .venv-halmos && .venv-halmos/bin/pip install -q halmos==0.3.3; }
  PATH="$PWD/.venv-halmos/bin:$PATH"
fi
exec halmos --contract SymbolicTest "$@"
