#!/bin/zsh
# Runs the shared JuniorOS agent conformance harness (v2) on a built `upkeep` helper (CLI and `upkeep mcp`), inside
# the harness's sandbox, against the fake control socket in agent-conformance.fixture.json, then the app suite
# (script/mcp_selftest.py: skills, tasks, restart and the modern routing checks, T3). UPKEEP_HOME points at a
# disposable folder, so the real app is never contacted or started. No window, network or real HOME is used.
# Must run outside any other sandbox (sandbox-exec does not nest); otherwise every rule is NOT RUN and it exits 1.
# Usage: zsh script/agent-conformance.sh <built Upkeep.app/Contents/Helpers/upkeep> [report.json]
#        zsh script/agent-conformance.sh <helper built from untouched main> --capture-baseline
#          (records HEAD as the baseline revision; run it on the main checkout itself)
# AGENT_DEVELOPMENT_ROOT (or DEVELOPMENT_ROOT): folder holding Tools/agent_conformance.py (default: JuniorOS Development).
# UPKEEP_APP_SUITE_RESULT: ingest that app-suite result for this revision instead of running the self-test.
# Exit 0 only when every required rule passes. Scratch is removed on exit.
set -euo pipefail
src="${0:A:h:h}"
helper="${1:?usage: agent-conformance.sh <path to built upkeep helper> [report.json | --capture-baseline]}"
development="${AGENT_DEVELOPMENT_ROOT:-${DEVELOPMENT_ROOT:-$HOME/JuniorOS/02 Projects/Development}}"
scratch=$(mktemp -d /private/tmp/upkeep-conformance.XXXXXX)  # the fake socket path must stay under 104 bytes
trap 'rm -rf "$scratch"' EXIT
argv() { python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1:]))' "$@" }
fixture="$src/script/agent-conformance.fixture.json" baseline="$src/script/agent-conformance.baseline.json"
args=(--cli "$(argv "$helper")" --mcp "$(argv "$helper" mcp)" --fixture "$fixture" --baseline "$baseline"
  --home "$scratch" --revision "$(git -C "$src" rev-parse HEAD)$(git -C "$src" diff --quiet HEAD -- || print -- -dirty)")
if [[ "${2:-}" == --capture-baseline ]]; then
  python3 -I "$development/Tools/agent_conformance.py" "${args[@]}" --capture-baseline
  exit
fi
export UPKEEP_CONFORMANCE_HELPER="$helper"  # the app suite's self-test runs this same helper
suite=(--run-app-suite)
[[ -n "${UPKEEP_APP_SUITE_RESULT:-}" ]] && suite=(--app-suite-result "$UPKEEP_APP_SUITE_RESULT")
result=0
python3 -I "$development/Tools/agent_conformance.py" "${args[@]}" "${suite[@]}" --evidence-out "$scratch/evidence.json" \
  --report "${2:-/private/tmp/upkeep-conformance-report.json}" || result=$?
selftest="$development/Tools/agent_conformance_selftest.py"
[[ ! -f "$selftest" ]] || python3 -I "$selftest" --evidence "$scratch/evidence.json" --fixture "$fixture" --baseline "$baseline" || result=1
exit $result
