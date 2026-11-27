#!/bin/zsh
# Runs the shared JuniorOS agent conformance harness on a built `upkeep` helper (CLI and `upkeep mcp`),
# against the fake control socket in agent-conformance.fixture.json. UPKEEP_HOME points at the harness's
# disposable HOME, so the real app is never contacted or started. No window, network or real HOME is used.
# Usage: zsh script/agent-conformance.sh <built Upkeep.app/Contents/Helpers/upkeep> [--capture-baseline]
#   (capture only with a helper built from an untouched main checkout)
# DEVELOPMENT_ROOT: folder holding Tools/agent_conformance.py (default: JuniorOS Development).
# Prints the report path; exit 0 only when every required rule passes.
set -euo pipefail
src="${0:A:h:h}"
helper="${1:?usage: agent-conformance.sh <path to built upkeep helper> [--capture-baseline]}"
development="${DEVELOPMENT_ROOT:-$HOME/JuniorOS/02 Projects/Development}"
scratch=$(mktemp -d /private/tmp/upkeep-conformance.XXXXXX)  # the fake socket path must stay under 104 bytes
argv() { python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@" }
args=(--cli "$(argv "$helper")" --mcp "$(argv "$helper" mcp)"
  --fixture "$src/script/agent-conformance.fixture.json" --baseline "$src/script/agent-conformance.baseline.json"
  --home "$scratch" --revision "$(git -C "$src" rev-parse HEAD)$(git -C "$src" diff --quiet HEAD -- || print -- -dirty)")
if [[ "${2:-}" == --capture-baseline ]]; then
  python3 -I "$development/Tools/agent_conformance.py" "${args[@]}" --capture-baseline
  rm -rf "$scratch"
else
  python3 -I "$development/Tools/agent_conformance.py" "${args[@]}" --report "$scratch/report.json"
fi
