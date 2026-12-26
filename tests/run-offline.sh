#!/usr/bin/env bash
# Run the tests that need no Windows host, for a plain Linux machine. Run `npm ci` first.
# Needs bash, git, jq, curl, flock, ip and ss (iproute2), node, python3 and shellcheck.
# Parts that need Windows print SKIP or are not listed here; see README.md "Tests".
set -u
[[ ${1-} == --help || ${1-} == -h ]] && { printf 'Usage: tests/run-offline.sh\nexit: 0 all passed, 1 a test failed, 69 a required tool is missing\n'; exit 0; }
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 1
cd -- "$repo" || exit 1

missing=()
for tool in git jq curl flock ip ss node python3 shellcheck; do
  command -v "$tool" >/dev/null || missing+=("$tool")
done
(( ${#missing[@]} == 0 )) || { printf 'missing required tools: %s\n' "${missing[*]}" >&2; exit 69; }
[[ -d node_modules/playwright-core && -d node_modules/ws ]] || { echo 'run "npm ci" first' >&2; exit 69; }

# Tells the tests to skip their Windows blocks even when this machine is WSL.
export WSL_BRIDGE_OFFLINE=1
unset WSL_INTEROP

tests=(
  'test-resolver.sh'
  'test-help.sh'
  'test-stable-link.sh'
  'test-cdp-context-proxy.sh'
  'test-chrome-doctor.sh'
  'test-chrome-kill-quoting.sh'
  'test-chrome-signin.sh'
  'test-bridge-fixes.sh'
  'test-windows-scripts.sh'
  'test-wrapper-failure.sh'
  'test-mcp-wrapper-pins.sh'
  'test-onboard-browser.sh'
  'test-install-browser-real-agent.sh'
  'test-open-trigger-server.sh'
  'test-open-url.sh --delivery'
  'test-open-url.sh --escaping'
  'test-open-url.sh --scheme-gate'
  'test-open-url.sh --cwd-cmdlet'
  'test-open-url.sh --discovery'
  'test-open-url.sh --help-contract'
  'test-open-url.sh --failure-reasons'
  'test-process-control.sh --start-time'
)

failed=()
for spec in "${tests[@]}"; do
  read -r -a argv <<<"$spec"
  printf '=== %s\n' "$spec"
  bash "tests/${argv[0]}" "${argv[@]:1}" </dev/null || failed+=("$spec")
done

if (( ${#failed[@]} )); then
  printf '\nFAILED (%d of %d):\n' "${#failed[@]}" "${#tests[@]}"
  printf '  %s\n' "${failed[@]}"
  exit 1
fi
printf '\nPASSED: %d of %d test runs\n' "${#tests[@]}" "${#tests[@]}"
