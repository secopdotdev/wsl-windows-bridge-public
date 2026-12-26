#!/usr/bin/env bash
#
# Live test harness for the NAT-mode Chrome CDP bridge
# (bin/win-chrome-ensure / bin/win-chrome-kill / scripts/chrome-drive-demo.mjs). Mirrors
# tests/test-process-control.sh's structure and leak-safety discipline, generalized from
# win-launch/win-kill's pid+image-name+start-time identity tuple to Chrome's ref-counted
# owner-marker teardown model (bin/win-chrome-ensure/bin/win-chrome-kill --owner-pid).
#
# --quick     Fast liveness round-trip: bin/win-chrome-ensure --owner-pid $$ (verify ready),
#             then bin/win-chrome-kill --owner-pid $$ (verify killed, since it's the only
#             owner), then a --force call against the now-torn-down instance (verify
#             reason:"not_found"). No live browser drive. Target: well under 30 seconds.
# --drive     Runs scripts/chrome-drive-demo.mjs (the full navigate->fill->click->
#             screenshot->teardown proof, self-registering/self-deregistering its own owner
#             marker via its own try/finally), then independently asserts zero chrome.exe
#             remain afterward via bin/win-pwsh -- not just the demo script's own exit code.
# --teardown  Two independent,
#             consecutive launch->kill cycles in a single run, each followed by its own
#             zero-chrome.exe-count assertion (the "twice in a row"
#             pattern).
# --devtools-proof  Statically confirms
#             bin/chrome-devtools-mcp-windows invokes chrome-devtools-mcp
#             with --browserUrl only (no conflicting --userDataDir/--executablePath), then
#             connects to the shared instance's own live-resolved cdp_url and confirms
#             chrome://version's rendered text is genuinely Windows-native Chrome (a "C:\"
#             executable path, no /usr/bin or /opt/ WSL-local markers).
# --concurrency  Proves bin/win-chrome-ensure's flock-protected critical section: two
#             bin/win-chrome-ensure --owner-pid <distinct-live-PID> invocations launched in
#             parallel background subshells, both awaited, then asserts via a Get-CimInstance
#             root-process count (CommandLine matching both port+profile markers, no --type=
#             flag -- i.e. the browser process itself, not a child) that exactly ONE root
#             chrome.exe resulted, not two.
# --resolver-failure  Regression proof for the unreachable resolution-failure guard (see
#             run_resolver_failure_mode below for the defect): stubs bin/resolve-windows-host (via
#             WIN_CHROME_ENSURE_RESOLVE_WINDOWS_HOST_OVERRIDE) to fail with empty stdout, exactly
#             matching bin/resolve-windows-host's own real failure contract, and asserts
#             bin/win-chrome-ensure exits 5 with {"ready":false,"reason":"host_resolution_failed"}
#             and spawns zero chrome.exe -- never touches the real resolver or live network state.
# --mcp-teardown  Regression proof for the never-deregistered MCP owner (see
#             mcp_teardown_one_bridge below): for each of the two MCP bridge scripts,
#             stubs win-chrome-ensure/win-chrome-kill/npx (via WIN_CHROME_ENSURE_OVERRIDE,
#             WIN_CHROME_KILL_OVERRIDE, and a PATH-prepended fake npx), runs the real bridge
#             script in the background, asserts the ensure stub was registered under the
#             wrapper's own PID, sends SIGTERM to the wrapper, and asserts the kill stub was
#             deregistered under that SAME PID -- proving the exec-without-teardown defect is
#             fixed. Also proves two defects review found in this
#             fix's first draft: the stub npx reads a real piped stdin line (proving the `<&0`
#             redirect actually preserves the MCP stdio stream, not /dev/null), and forks a
#             genuinely distinct (BASHPID-tracked, not $$-aliased) TERM-ignoring descendant
#             (proving the wrapper's SIGKILL escalation reaches the whole process GROUP, not
#             just the immediate npx PID). Never touches real Chrome or Windows state.
# (no flag)   Full suite: --drive, --teardown, --devtools-proof, --concurrency,
#             --resolver-failure, then --mcp-teardown, sequentially.

set -u
set -o pipefail


usage() {
  printf 'Usage: tests/test-chrome-automation.sh [--quick|--drive|--teardown|--devtools-proof|--concurrency|--resolver-failure|--mcp-teardown]\n' >&2
}

fail_case() {
  printf 'FAIL %s: %s\n' "$1" "$2" >&2
  exit 1
}

if (( $# > 1 )); then
  usage
  exit 64
fi

if ! repo_root=$(cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P); then
  fail_case setup 'could not resolve repository root'
fi
readonly repo_root
readonly CHROME_DEVTOOLS_BRIDGE_SCRIPT="$repo_root/bin/chrome-devtools-mcp-windows"
readonly PLAYWRIGHT_BRIDGE_SCRIPT="$repo_root/bin/playwright-mcp-windows"

readonly WIN_CHROME_ENSURE="$repo_root/bin/win-chrome-ensure"
readonly WIN_CHROME_KILL="$repo_root/bin/win-chrome-kill"
readonly WIN_PWSH="$repo_root/bin/win-pwsh"
readonly DRIVE_DEMO="$repo_root/scripts/chrome-drive-demo.mjs"

node_bin=$(command -v node) ||
  fail_case setup 'required executable is missing or unusable: node'
readonly node_bin

for required_path in \
  "$WIN_CHROME_ENSURE" \
  "$WIN_CHROME_KILL" \
  "$WIN_PWSH" \
  /usr/bin/jq
do
  [[ -x "$required_path" ]] ||
    fail_case setup "required executable is missing or unusable: $required_path"
done
[[ -f "$DRIVE_DEMO" ]] ||
  fail_case setup "required file is missing: $DRIVE_DEMO"

# tracked_owners holds one owner-pid entry per bin/win-chrome-ensure registration this script has
# made but not yet released via bin/win-chrome-kill --owner-pid. cleanup_tracked_owners
# (registered as an EXIT trap below) is the leak-safety net for a failed assertion mid-run --
# same discipline as tests/test-process-control.sh's cleanup_tracked_processes, generalized to
# Chrome's owner-marker model.
declare -a tracked_owners=()

cleanup_tracked_owners() {
  local entry

  for entry in "${tracked_owners[@]}"; do
    [[ -n "$entry" ]] || continue
    "$WIN_CHROME_KILL" --owner-pid "$entry" >/dev/null 2>&1 || :
  done
}
trap cleanup_tracked_owners EXIT

untrack_owner() {
  local entry=$1
  local kept=()
  local item

  for item in "${tracked_owners[@]}"; do
    [[ "$item" == "$entry" ]] || kept+=("$item")
  done
  tracked_owners=("${kept[@]}")
}

require_ready_envelope() {
  local case_name=$1
  local envelope=$2

  if ! /usr/bin/jq -e \
      'type == "object" and
       .ready == true and
       (.cdp_url | type == "string" and length > 0) and
       (.action | type == "string") and
       (.owner_pid | type == "number")' \
      <<<"$envelope" >/dev/null 2>&1
  then
    printf 'Captured output: %s\n' "$envelope" >&2
    fail_case "$case_name" 'ensure output is not the expected ready envelope shape'
  fi
}

check_interop_denial() {
  local case_name=$1
  local envelope=$2

  if /usr/bin/jq -e \
      '(.stderr | contains("UtilBindVsockAnyPort")) and
       (.stderr | contains("socket failed 1"))' \
      <<<"$envelope" >/dev/null 2>&1
  then
    /usr/bin/jq -r '.stderr' <<<"$envelope" >&2
    fail_case "$case_name" \
      'WSL host interop was denied; rerun with approved host-interop permission'
  fi
}

# win_pwsh_int_count case_name powershell_command
# Runs a bin/win-pwsh command expected to print a single non-negative integer to stdout and
# echoes that integer. Callers MUST end powershell_command with '; exit 0' -- same pwsh.exe
# exit-code-vs-$? gotcha tests/test-process-control.sh's own copy of this helper documents:
# Get-Process -ErrorAction SilentlyContinue against zero matches still taints $?, which would
# otherwise make a correct zero-count result look like a win-pwsh failure.
win_pwsh_int_count() {
  local case_name=$1
  local command=$2
  local envelope
  local count

  envelope=$("$WIN_PWSH" -Command "$command")
  check_interop_denial "$case_name" "$envelope"

  if ! /usr/bin/jq -e '.exit_code == 0' <<<"$envelope" >/dev/null 2>&1; then
    printf 'win-pwsh output: %s\n' "$envelope" >&2
    fail_case "$case_name" 'win-pwsh count query failed'
  fi

  count=$(/usr/bin/jq -r '.stdout' <<<"$envelope")
  count=${count//[[:space:]]/}
  [[ -n "$count" ]] || count=0

  if [[ ! "$count" =~ ^[0-9]+$ ]]; then
    printf 'win-pwsh output: %s\n' "$envelope" >&2
    fail_case "$case_name" "could not parse integer count from win-pwsh output: $count"
  fi

  printf '%s\n' "$count"
}

# assert_zero_process_count case_name process_name
# Asserts zero live processes named process_name exist system-wide right now. Same shape as
# tests/test-process-control.sh's own copy, keyed on "chrome" here instead of "winver"/"Notepad".
assert_zero_process_count() {
  local case_name=$1
  local process_name=$2
  local count

  count=$(win_pwsh_int_count "$case_name" \
    "Get-Process -Name $process_name -ErrorAction SilentlyContinue | Measure-Object | Select-Object -ExpandProperty Count; exit 0")

  if (( count != 0 )); then
    fail_case "$case_name" "a $process_name process remains (count=$count)"
  fi
}

# assert_process_count_at_baseline case_name process_name
# Asserts process_name's live count matches PRE_EXISTING_CHROME_COUNT (captured once, before this
# run touched anything) -- NOT that it's zero. The operator can
# have a legitimate, persistent, agent-driven Chrome instance concurrently running throughout a
# test run; automation has to coexist with it, not eliminate it. A bare
# assert_zero_process_count would fail every run in exactly that (expected, common) environment --
# this is the scoped replacement for any assertion checking "no leaked automation process."
assert_process_count_at_baseline() {
  local case_name=$1
  local process_name=$2
  local count

  count=$(win_pwsh_int_count "$case_name" \
    "Get-Process -Name $process_name -ErrorAction SilentlyContinue | Measure-Object | Select-Object -ExpandProperty Count; exit 0")

  if (( count != PRE_EXISTING_CHROME_COUNT )); then
    fail_case "$case_name" "a $process_name process count of $count does not match the pre-existing baseline of $PRE_EXISTING_CHROME_COUNT -- possible leaked automation process or unexpected disturbance"
  fi
}

# assert_nonzero_process_count case_name process_name
# The teardown proof's complementary assertion: confirms Chrome actually came up after
# bin/win-chrome-ensure reported ready, before we tear it back down again -- so a false-positive
# "zero leaks" reading (e.g. Chrome never actually launched) can't masquerade as a pass.
assert_nonzero_process_count() {
  local case_name=$1
  local process_name=$2
  local count

  count=$(win_pwsh_int_count "$case_name" \
    "Get-Process -Name $process_name -ErrorAction SilentlyContinue | Measure-Object | Select-Object -ExpandProperty Count; exit 0")

  if (( count == 0 )); then
    fail_case "$case_name" "no $process_name process found (expected at least one live instance)"
  fi
}

# run_quick_mode: fast liveness round-trip, no live browser drive. Target: well under 30s.
run_quick_mode() {
  local owner_pid=$$
  local ensure_envelope
  local ensure_status
  local kill_envelope
  local kill_status
  local force_envelope

  ensure_envelope=$("$WIN_CHROME_ENSURE" --owner-pid "$owner_pid")
  ensure_status=$?
  if (( ensure_status != 0 )); then
    printf 'Captured output: %s\n' "${ensure_envelope:-<empty>}" >&2
    fail_case quick-ensure 'bin/win-chrome-ensure failed'
  fi
  require_ready_envelope quick-ensure "$ensure_envelope"
  tracked_owners+=("$owner_pid")

  kill_envelope=$("$WIN_CHROME_KILL" --owner-pid "$owner_pid")
  kill_status=$?
  if (( kill_status != 0 )); then
    printf 'Kill output: %s\n' "$kill_envelope" >&2
    fail_case quick-kill "bin/win-chrome-kill --owner-pid failed (exit $kill_status)"
  fi
  if ! /usr/bin/jq -e '.killed == true' <<<"$kill_envelope" >/dev/null 2>&1; then
    printf 'Kill output: %s\n' "$kill_envelope" >&2
    fail_case quick-kill 'kill did not report killed:true (was another owner still registered?)'
  fi
  untrack_owner "$owner_pid"

  force_envelope=$("$WIN_CHROME_KILL" --force)
  if ! /usr/bin/jq -e '.killed == false and .reason == "not_found"' \
      <<<"$force_envelope" >/dev/null 2>&1
  then
    printf 'Force-kill output: %s\n' "$force_envelope" >&2
    fail_case quick-force-not-found \
      '--force against an already-torn-down instance did not report killed:false/reason:not_found'
  fi

  printf 'PASS quick (ensure->kill round-trip + --force not_found check)\n'
}

# run_teardown_cycle cycle_num: one full ensure->assert-live->kill->assert-dead cycle, reusing
# the same $$ as the owner pid across both cycles within one script invocation (matches the
# script's own single-shell-invocation discipline -- $$ differs across
# separate Bash tool invocations, but stays constant for the lifetime of this one script run).
run_teardown_cycle() {
  local cycle_num=$1
  local owner_pid=$$
  local ensure_envelope
  local ensure_status
  local kill_envelope
  local kill_status

  ensure_envelope=$("$WIN_CHROME_ENSURE" --owner-pid "$owner_pid")
  ensure_status=$?
  if (( ensure_status != 0 )); then
    printf 'Captured output: %s\n' "${ensure_envelope:-<empty>}" >&2
    fail_case "teardown-cycle-$cycle_num" 'bin/win-chrome-ensure failed'
  fi
  require_ready_envelope "teardown-cycle-$cycle_num" "$ensure_envelope"
  tracked_owners+=("$owner_pid")

  assert_nonzero_process_count "teardown-cycle-$cycle_num-launched" chrome

  kill_envelope=$("$WIN_CHROME_KILL" --owner-pid "$owner_pid")
  kill_status=$?
  if (( kill_status != 0 )); then
    printf 'Kill output: %s\n' "$kill_envelope" >&2
    fail_case "teardown-cycle-$cycle_num" "bin/win-chrome-kill failed (exit $kill_status)"
  fi
  if ! /usr/bin/jq -e '.killed == true' <<<"$kill_envelope" >/dev/null 2>&1; then
    printf 'Kill output: %s\n' "$kill_envelope" >&2
    fail_case "teardown-cycle-$cycle_num" 'kill did not report killed:true'
  fi
  untrack_owner "$owner_pid"

  assert_process_count_at_baseline "teardown-cycle-$cycle_num-torn-down" chrome

  printf 'PASS teardown-cycle-%s (owner_pid=%s)\n' "$cycle_num" "$owner_pid"
}

# run_teardown_mode: the "twice in a row, zero leaked
# processes" proof -- two independent, consecutive launch->kill cycles in this single run.
run_teardown_mode() {
  run_teardown_cycle 1
  run_teardown_cycle 2

  printf 'PASS teardown (2 cycles, zero leaks)\n'
}

# run_drive_mode: the full, unmodified drive proof. chrome-drive-demo.mjs registers and
# deregisters its own owner marker (keyed on its own process.pid) via its own try/finally, so
# this harness does not track an owner for it -- it only runs the script and then independently
# reconfirms zero chrome.exe remain, rather than trusting the demo script's own exit code alone.
run_drive_mode() {
  local drive_output
  local drive_status

  drive_output=$("$node_bin" "$DRIVE_DEMO" /tmp/test-chrome-automation-drive-proof.png 2>&1)
  drive_status=$?
  printf '%s\n' "$drive_output"
  if (( drive_status != 0 )); then
    fail_case drive 'scripts/chrome-drive-demo.mjs failed'
  fi

  assert_process_count_at_baseline drive-final-check chrome

  printf 'PASS drive (chrome-drive-demo.mjs, zero leaks)\n'
}

# run_devtools_proof_mode: the full proof. A static check re-asserts
# bin/chrome-devtools-mcp-windows's own bridge construction (--browserUrl
# present, no conflicting --userDataDir/--executablePath), grepping the actual file content, not
# a hardcoded copy of it -- so the check stays true if that script ever changes. Then a live
# check connects to the shared instance's own live-resolved cdp_url (never a hardcoded address)
# and confirms chrome://version's rendered text is genuinely Windows-native Chrome.
run_devtools_proof_mode() {
  local owner_pid=$$
  local ensure_envelope
  local ensure_status
  local cdp_url
  local proof_script
  local node_status
  local kill_envelope

  [[ -f "$CHROME_DEVTOOLS_BRIDGE_SCRIPT" ]] ||
    fail_case devtools-proof-bridge-construction \
      "bridge script not found: $CHROME_DEVTOOLS_BRIDGE_SCRIPT"

  grep -q -- '--browserUrl' "$CHROME_DEVTOOLS_BRIDGE_SCRIPT" ||
    fail_case devtools-proof-bridge-construction \
      "$CHROME_DEVTOOLS_BRIDGE_SCRIPT does not invoke chrome-devtools-mcp with --browserUrl"

  if grep -v '^[[:space:]]*#' "$CHROME_DEVTOOLS_BRIDGE_SCRIPT" | grep -Eq -- '--userDataDir|--executablePath'; then
    fail_case devtools-proof-bridge-construction \
      "$CHROME_DEVTOOLS_BRIDGE_SCRIPT passes a conflicting --userDataDir/--executablePath flag alongside --browserUrl"
  fi

  printf 'PASS devtools-proof-bridge-construction (%s uses --browserUrl only)\n' \
    "$CHROME_DEVTOOLS_BRIDGE_SCRIPT"

  ensure_envelope=$("$WIN_CHROME_ENSURE" --owner-pid "$owner_pid")
  ensure_status=$?
  if (( ensure_status != 0 )); then
    printf 'Captured output: %s\n' "${ensure_envelope:-<empty>}" >&2
    fail_case devtools-proof 'bin/win-chrome-ensure failed'
  fi
  require_ready_envelope devtools-proof "$ensure_envelope"
  tracked_owners+=("$owner_pid")

  cdp_url=$(/usr/bin/jq -r '.cdp_url // empty' <<<"$ensure_envelope")
  [[ -n "$cdp_url" ]] ||
    fail_case devtools-proof 'ensure envelope did not carry a non-empty cdp_url'

  # Created directly under repo_root (not /tmp) so Node's ESM bare-specifier resolution for
  # 'playwright-core' finds this repo's own node_modules/ as a sibling directory.
  proof_script=$(mktemp -p "$repo_root" --suffix=.mjs) ||
    fail_case devtools-proof 'could not create temp proof script'

  cat >"$proof_script" <<'NODE_EOF'
import { chromium } from 'playwright-core';

const cdpUrl = process.env.DEVTOOLS_PROOF_CDP_URL;
const browser = await chromium.connectOverCDP(cdpUrl);
try {
  const context = browser.contexts()[0] ?? (await browser.newContext());
  const page = await context.newPage();
  try {
    await page.goto('chrome://version');
    const text = await page.evaluate(() => document.body.innerText);

    if (!text.includes('C:\\')) {
      console.error('FAIL: chrome://version text does not contain a Windows executable path (C:\\)');
      process.exit(1);
    }
    if (text.includes('/usr/bin') || text.includes('/opt/')) {
      console.error('FAIL: chrome://version text contains a WSL-local Linux install marker');
      process.exit(1);
    }
    console.log('PASS: chrome://version Executable Path is Windows-native, not WSL-local');
  } finally {
    await page.close();
  }
} finally {
  await browser.close();
}
NODE_EOF

  DEVTOOLS_PROOF_CDP_URL="$cdp_url" "$node_bin" "$proof_script"
  node_status=$?
  rm -f -- "$proof_script"

  if (( node_status != 0 )); then
    fail_case devtools-proof 'chrome://version Windows-executable-path proof failed'
  fi

  kill_envelope=$("$WIN_CHROME_KILL" --owner-pid "$owner_pid")
  if /usr/bin/jq -e '.killed == true or .reason == "not_last_owner"' <<<"$kill_envelope" >/dev/null 2>&1
  then
    untrack_owner "$owner_pid"
  else
    printf 'Kill output: %s\n' "$kill_envelope" >&2
    fail_case devtools-proof 'bin/win-chrome-kill --owner-pid failed unexpectedly'
  fi

  printf 'PASS devtools-proof (chrome://version confirms Windows-side Chrome over the NAT bridge)\n'
}

# run_concurrency_mode: proves bin/win-chrome-ensure's flock-protected critical section closes
# the race where two concurrent invocations could both observe "owners dir empty + Chrome dead"
# and race to launch two independent Chrome instances. owner_a is this script's own $$; owner_b
# is a real, live, kill -0-checkable PID from a short-lived background `sleep` subshell -- both
# real enough for bin/win-chrome-ensure's own liveness/staleness-sweep logic to treat as genuine
# owners, distinct from each other.
run_concurrency_mode() {
  local owner_a=$$
  local owner_b
  local envelope_a envelope_b
  local pid_a pid_b
  local status_a status_b
  local out_a out_b
  local root_count

  out_a=$(mktemp -p "$repo_root" --suffix=.concurrency-a.json) ||
    fail_case concurrency 'could not create temp output file (a)'
  out_b=$(mktemp -p "$repo_root" --suffix=.concurrency-b.json) ||
    fail_case concurrency 'could not create temp output file (b)'

  sleep 30 &
  owner_b=$!

  "$WIN_CHROME_ENSURE" --owner-pid "$owner_a" >"$out_a" 2>&1 &
  pid_a=$!
  "$WIN_CHROME_ENSURE" --owner-pid "$owner_b" >"$out_b" 2>&1 &
  pid_b=$!

  wait "$pid_a"; status_a=$?
  wait "$pid_b"; status_b=$?

  envelope_a=$(cat -- "$out_a")
  envelope_b=$(cat -- "$out_b")
  rm -f -- "$out_a" "$out_b"

  if (( status_a != 0 )); then
    printf 'Captured output (a): %s\n' "$envelope_a" >&2
    fail_case concurrency 'first parallel bin/win-chrome-ensure invocation failed'
  fi
  if (( status_b != 0 )); then
    printf 'Captured output (b): %s\n' "$envelope_b" >&2
    fail_case concurrency 'second parallel bin/win-chrome-ensure invocation failed'
  fi

  require_ready_envelope concurrency-a "$envelope_a"
  require_ready_envelope concurrency-b "$envelope_b"
  tracked_owners+=("$owner_a" "$owner_b")

  # Root-process count: CommandLine matching both port+profile markers, WITHOUT --type= --
  # a child (renderer/gpu/utility/crashpad-handler) process always carries --type=, while the
  # root/browser process command line never does (confirmed this phase's live process-tree
  # investigation). Exactly one such root process must exist -- not two -- proving the flock
  # mutex prevented a duplicate launch.
  root_count=$(win_pwsh_int_count concurrency-root-count \
    "(Get-CimInstance Win32_Process -Filter \"Name='chrome.exe'\" | Where-Object { \$_.CommandLine -like '*--remote-debugging-port=19222*' -and \$_.CommandLine -like '*user-data-dir=C:\\tmp\\playwright-chrome-profile*' -and \$_.CommandLine -notlike '*--type=*' } | Measure-Object).Count; exit 0")

  if (( root_count != 1 )); then
    fail_case concurrency "expected exactly 1 root chrome.exe after two parallel ensure calls, found $root_count"
  fi

  kill_a=$("$WIN_CHROME_KILL" --owner-pid "$owner_a")
  if /usr/bin/jq -e '.killed == true or .reason == "not_last_owner"' <<<"$kill_a" >/dev/null 2>&1; then
    untrack_owner "$owner_a"
  else
    printf 'Kill output (a): %s\n' "$kill_a" >&2
    fail_case concurrency 'bin/win-chrome-kill --owner-pid failed unexpectedly (a)'
  fi

  kill_b=$("$WIN_CHROME_KILL" --owner-pid "$owner_b")
  if /usr/bin/jq -e '.killed == true or .reason == "not_last_owner"' <<<"$kill_b" >/dev/null 2>&1; then
    untrack_owner "$owner_b"
  else
    printf 'Kill output (b): %s\n' "$kill_b" >&2
    fail_case concurrency 'bin/win-chrome-kill --owner-pid failed unexpectedly (b)'
  fi

  kill "$owner_b" 2>/dev/null || :
  wait "$owner_b" 2>/dev/null || :

  assert_process_count_at_baseline concurrency-final-check chrome

  printf 'PASS concurrency (exactly 1 root chrome.exe after two parallel bin/win-chrome-ensure calls)\n'
}

# run_resolver_failure_mode: regression proof for a guard that could never fire. Goal-verification
# found bin/win-chrome-ensure's resolution-failure guard unreachable: the script sets `set -u` but
# never `set -o pipefail`, and bin/resolve-windows-host's documented failure exits both produce
# EMPTY stdout, which `jq -r` happily consumes with exit 0. The pipeline therefore reported jq's 0,
# `|| exit 5` never fired, and windows_target silently became the empty string -- so a failed
# resolution produced a bogus CDP URL and a launched, ownerless Chrome instead of a clean exit 5.
# Stubs bin/resolve-windows-host with a
# script that mirrors its own real failure contract (nonzero exit, empty stdout -- see
# bin/resolve-windows-host's nat_default_route_malformed/unsupported_networking_mode branches),
# points bin/win-chrome-ensure at the stub via WIN_CHROME_ENSURE_RESOLVE_WINDOWS_HOST_OVERRIDE, and
# asserts the resolution-failure guard fires: exit 5, {"ready":false,"reason":"host_resolution_failed"}
# on stdout, and zero chrome.exe spawned. Never touches the real resolver or live network state.
run_resolver_failure_mode() {
  local owner_pid=$$
  local stub_dir
  local stub_resolver
  local ensure_envelope
  local ensure_status

  stub_dir=$(mktemp -d) ||
    fail_case resolver-failure 'could not create temp directory for stub resolver'
  stub_resolver="$stub_dir/resolve-windows-host"

  cat >"$stub_resolver" <<'STUB_EOF'
#!/usr/bin/env bash
printf 'nat_default_route_malformed=stubbed-failure-for-test\n' >&2
exit 3
STUB_EOF
  chmod +x "$stub_resolver" ||
    fail_case resolver-failure 'could not make stub resolver executable'

  ensure_envelope=$(
    WIN_CHROME_ENSURE_RESOLVE_WINDOWS_HOST_OVERRIDE="$stub_resolver" \
      "$WIN_CHROME_ENSURE" --owner-pid "$owner_pid" 2>/dev/null
  )
  ensure_status=$?

  rm -rf -- "$stub_dir"

  if (( ensure_status != 5 )); then
    printf 'Captured output: %s\n' "${ensure_envelope:-<empty>}" >&2
    fail_case resolver-failure "expected exit 5, got $ensure_status"
  fi

  if ! /usr/bin/jq -e \
      'type == "object" and .ready == false and .reason == "host_resolution_failed"' \
      <<<"$ensure_envelope" >/dev/null 2>&1
  then
    printf 'Captured output: %s\n' "${ensure_envelope:-<empty>}" >&2
    fail_case resolver-failure \
      'ensure output is not {"ready":false,"reason":"host_resolution_failed"}'
  fi

  assert_process_count_at_baseline resolver-failure-no-leak chrome

  printf 'PASS resolver-failure (stubbed resolver failure -> exit 5, host_resolution_failed, zero chrome.exe spawned)\n'
}

# mcp_teardown_one_bridge bridge_script case_name: regression proof, for a single MCP bridge
# script, of an ownership registration that could never be released. Both bridge scripts used to
# call `bin/win-chrome-ensure --owner-pid "$$"` and then `exec npx ...` -- and `exec` replaces the
# shell's process image, so no trap or cleanup could ever run. The registered owner became
# permanently the MCP *server* process, which Claude Code simply terminates, leaving the marker
# behind forever and the shared Chrome owned by nobody.
# Stubs win-chrome-ensure/win-chrome-kill (via WIN_CHROME_ENSURE_OVERRIDE /
# WIN_CHROME_KILL_OVERRIDE, pointing at direct paths -- no PATH lookup needed) and npx (via a
# PATH-prepended stub directory, since the bridge script invokes npx by bare name). The stub npx
# traps TERM/INT to exit 0 immediately and otherwise loops sleeping, simulating a long-running MCP
# server child that only stops when signaled. Runs the real bridge script under test in the
# background, captures its own PID (the wrapper's PID, since the bridge script is a plain external
# command backgrounded directly -- no subshell indirection), polls (bounded, 5s) for the ensure
# stub's registered marker, asserts its content equals the wrapper's own PID, sends SIGTERM, polls
# (bounded, 5s) for the wrapper process to exit, then asserts the kill stub's deregistered marker
# exists and ALSO equals that same wrapper PID -- proving the exact
# registered-PID-never-deregistered defect is now fixed. Never touches real Chrome or Windows state.
mcp_teardown_one_bridge() {
  local bridge_script=$1
  local case_name=$2
  local stub_dir
  local state_dir
  local stub_ensure
  local stub_kill
  local stub_npx
  local owners_dir
  local owners_lock_file
  local wrapper_pid
  local waited
  local registered_content
  local stdin_received_content
  local descendant_pid
  local deregistered_content

  stub_dir=$(mktemp -d) ||
    fail_case "mcp-teardown-$case_name" 'could not create temp stub directory'
  state_dir=$(mktemp -d) ||
    fail_case "mcp-teardown-$case_name" 'could not create temp state directory'

  mkdir -p "$stub_dir/bin" && cp -- "$bridge_script" "$stub_dir/bin/wrapper" && chmod +x "$stub_dir/bin/wrapper" ||
    fail_case "mcp-teardown-$case_name" 'could not copy the wrapper beside its stubs'
  stub_ensure="$stub_dir/bin/win-chrome-ensure"
  stub_kill="$stub_dir/bin/win-chrome-kill"
  stub_npx="$stub_dir/npx"
  # Review found an earlier draft of the MCP-teardown fix called bin/win-chrome-kill
  # unconditionally on every exit path, which could kill a DIFFERENT concurrent session's
  # freshly-launched Chrome if THIS session's own ensure call failed before registering
  # anything. The fix gates the real bridge script's cleanup on the actual owners-directory
  # marker file existing -- so this stub reproduces that same real, shared marker-file
  # convention (not just the "registered"/"deregistered" append-only logs above, which only
  # prove invocation history) via the WIN_CHROME_OWNERS_DIR_OVERRIDE/
  # WIN_CHROME_OWNERS_LOCK_OVERRIDE seams, entirely isolated in this test's own temp dirs.
  owners_dir="$state_dir/owners"
  mkdir -p "$owners_dir" ||
    fail_case "mcp-teardown-$case_name" 'could not create temp owners directory'
  owners_lock_file="$state_dir/owners.lock"

  cat >"$stub_ensure" <<EOF
#!/usr/bin/env bash
owner_pid=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    --owner-pid) owner_pid="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s' "\$owner_pid" >> "$state_dir/registered"
printf '%s' "\$owner_pid" > "$owners_dir/\$owner_pid"
printf '{"ready":true,"cdp_url":"http://stub-resolved-host:19222","action":"reused","owner_pid":%s}\n' "\${owner_pid:-0}"
EOF
  chmod +x "$stub_ensure" ||
    fail_case "mcp-teardown-$case_name" 'could not make stub win-chrome-ensure executable'

  cat >"$stub_kill" <<EOF
#!/usr/bin/env bash
owner_pid=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    --owner-pid) owner_pid="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s' "\$owner_pid" >> "$state_dir/deregistered"
rm -f -- "$owners_dir/\$owner_pid"
printf '{"killed":true,"reason":"ok","stragglers_killed":0}\n'
EOF
  chmod +x "$stub_kill" ||
    fail_case "mcp-teardown-$case_name" 'could not make stub win-chrome-kill executable'

  # Review found that the first draft of the MCP-teardown fix
  # backgrounded npx with NO explicit stdin redirection, which -- in a non-interactive
  # shell with job control off, confirmed empirically -- silently redirects a backgrounded
  # command's stdin to /dev/null, breaking the real MCP stdio protocol entirely. This stub
  # proves the fix's `<&0` redirect: it attempts a single bounded read from its own stdin
  # and records what it saw, so the assertion below can distinguish "received the real
  # piped content" from "got immediate EOF" (what the broken version would produce).
  # Review also found that escalating to SIGKILL
  # against only the leader PID can leave a real descendant running: npx's own process
  # can exit promptly on SIGTERM while the actual chrome-devtools-mcp/@playwright/mcp
  # binary it spawned ignores that same signal and lingers. This stub reproduces exactly
  # that shape -- a TERM-ignoring descendant subshell -- so the assertion below can prove
  # the wrapper's process-GROUP kill (not a leader-PID-only kill) is what reaches it.
  cat >"$stub_npx" <<EOF
#!/usr/bin/env bash
if read -r -t 2 stdin_line; then
  printf '%s' "\$stdin_line" > "$state_dir/stdin-received"
else
  printf '(no-line-within-timeout)' > "$state_dir/stdin-received"
fi
( trap '' TERM INT; echo \$BASHPID > "$state_dir/descendant-pid"; while :; do sleep 1; done ) &
descendant_pid=\$!
trap 'exit 0' TERM INT
wait "\$descendant_pid"
EOF
  chmod +x "$stub_npx" ||
    fail_case "mcp-teardown-$case_name" 'could not make stub npx executable'

  printf 'stdin-proof-line\n' | \
    WIN_MCP_NPX="$stub_npx" \
    WIN_CHROME_OWNERS_DIR_OVERRIDE="$owners_dir" \
    PATH="$stub_dir:$PATH" \
      "$stub_dir/bin/wrapper" >/dev/null 2>&1 &
  wrapper_pid=$!

  waited=0
  while [[ ! -f "$state_dir/registered" ]]; do
    sleep 0.2
    waited=$((waited + 1))
    if (( waited > 25 )); then
      pkill -KILL -f "$stub_npx" 2>/dev/null || :
      kill -KILL "$wrapper_pid" 2>/dev/null || :
      rm -rf -- "$stub_dir" "$state_dir"
      fail_case "mcp-teardown-$case_name" 'registered marker never appeared within 5s'
    fi
  done

  registered_content=$(cat -- "$state_dir/registered")
  if [[ "$registered_content" != "$wrapper_pid" ]]; then
    pkill -KILL -f "$stub_npx" 2>/dev/null || :
    kill -KILL "$wrapper_pid" 2>/dev/null || :
    rm -rf -- "$stub_dir" "$state_dir"
    fail_case "mcp-teardown-$case_name" \
      "registered marker content ($registered_content) does not match wrapper PID ($wrapper_pid)"
  fi

  waited=0
  while [[ ! -f "$state_dir/stdin-received" ]]; do
    sleep 0.2
    waited=$((waited + 1))
    if (( waited > 25 )); then
      pkill -KILL -f "$stub_npx" 2>/dev/null || :
      kill -KILL "$wrapper_pid" 2>/dev/null || :
      rm -rf -- "$stub_dir" "$state_dir"
      fail_case "mcp-teardown-$case_name" 'stdin-received marker never appeared within 5s'
    fi
  done

  stdin_received_content=$(cat -- "$state_dir/stdin-received")
  if [[ "$stdin_received_content" != "stdin-proof-line" ]]; then
    pkill -KILL -f "$stub_npx" 2>/dev/null || :
    kill -KILL "$wrapper_pid" 2>/dev/null || :
    rm -rf -- "$stub_dir" "$state_dir"
    fail_case "mcp-teardown-$case_name" \
      "backgrounded npx child did not receive the wrapper's real stdin (got '$stdin_received_content') -- the <&0 redirect regressed"
  fi

  waited=0
  while [[ ! -f "$state_dir/descendant-pid" ]]; do
    sleep 0.2
    waited=$((waited + 1))
    if (( waited > 25 )); then
      pkill -KILL -f "$stub_npx" 2>/dev/null || :
      kill -KILL "$wrapper_pid" 2>/dev/null || :
      rm -rf -- "$stub_dir" "$state_dir"
      fail_case "mcp-teardown-$case_name" 'descendant-pid marker never appeared within 5s'
    fi
  done
  descendant_pid=$(cat -- "$state_dir/descendant-pid")

  kill -TERM "$wrapper_pid" 2>/dev/null || :

  # ~10s bound, not ~5s: the wrapper's own bounded escalation loop (round-2 fix) can
  # itself take up to ~5s (polling the TERM-ignoring descendant before escalating to
  # SIGKILL) before the wrapper even reaches its own exit -- this must comfortably
  # outlast that inner bound, or a correctly-behaving wrapper would spuriously fail here.
  waited=0
  while kill -0 "$wrapper_pid" 2>/dev/null; do
    sleep 0.2
    waited=$((waited + 1))
    if (( waited > 50 )); then
      pkill -KILL -f "$stub_npx" 2>/dev/null || :
      kill -KILL "$wrapper_pid" 2>/dev/null || :
      rm -rf -- "$stub_dir" "$state_dir"
      fail_case "mcp-teardown-$case_name" 'wrapper process did not exit within 10s of SIGTERM'
    fi
  done
  wait "$wrapper_pid" 2>/dev/null || :

  # The TERM-ignoring descendant only dies once the wrapper's bounded (~5s) SIGKILL
  # escalation reaches it -- via a process-GROUP signal, not a leader-PID-only one
  # (round-2 regression proof). Poll a bit beyond that bound before failing.
  waited=0
  while kill -0 "$descendant_pid" 2>/dev/null; do
    sleep 0.2
    waited=$((waited + 1))
    if (( waited > 40 )); then
      # That fix's round-3 review found this cleanup itself targeted the wrong process
      # group (the descendant's own PID is not a group leader -- the setsid-created
      # group's ID is the LEADER's PID, which this test doesn't separately track).
      # pkill -f, scoped to this run's unique mktemp stub path, correctly reaps both
      # the leader and the descendant regardless of process-group boundaries.
      pkill -KILL -f "$stub_npx" 2>/dev/null || :
      rm -rf -- "$stub_dir" "$state_dir"
      fail_case "mcp-teardown-$case_name" \
        "TERM-ignoring descendant (pid $descendant_pid) survived the wrapper's teardown -- process-group SIGKILL escalation regressed"
    fi
  done

  if [[ ! -f "$state_dir/deregistered" ]]; then
    rm -rf -- "$stub_dir" "$state_dir"
    fail_case "mcp-teardown-$case_name" 'deregistered marker file was never created (MCP owner was never released)'
  fi

  deregistered_content=$(cat -- "$state_dir/deregistered")
  rm -rf -- "$stub_dir" "$state_dir"

  if [[ "$deregistered_content" != "$wrapper_pid" ]]; then
    fail_case "mcp-teardown-$case_name" \
      "deregistered marker content ($deregistered_content) does not match wrapper PID ($wrapper_pid) -- MCP owner was released for the wrong process"
  fi

  printf 'PASS mcp-teardown-%s (owner registered and deregistered under the same PID %s)\n' \
    "$case_name" "$wrapper_pid"
}

# run_mcp_teardown_mode: runs mcp_teardown_one_bridge against both bin/*-mcp-windows wrappers.
run_mcp_teardown_mode() {
  local script_name

  script_name=$(/usr/bin/basename -- "$CHROME_DEVTOOLS_BRIDGE_SCRIPT")
  mcp_teardown_one_bridge "$CHROME_DEVTOOLS_BRIDGE_SCRIPT" "$script_name"

  script_name=$(/usr/bin/basename -- "$PLAYWRIGHT_BRIDGE_SCRIPT")
  mcp_teardown_one_bridge "$PLAYWRIGHT_BRIDGE_SCRIPT" "$script_name"

  printf 'PASS mcp-teardown (both MCP bridge scripts deregister their owner marker on SIGTERM)\n'
}

# PRE_EXISTING_CHROME_COUNT: captured once here, before any mode does anything Chrome-related.
# The operator can have a legitimate, persistent, agent-driven
# Chrome instance concurrently running throughout a test run -- this harness has to
# coexist with that, not treat it as a leak. Every "no leaked automation process" check below
# (assert_process_count_at_baseline) compares against this value, never against a bare zero.
PRE_EXISTING_CHROME_COUNT=$(win_pwsh_int_count baseline \
  "(Get-Process -Name chrome -ErrorAction SilentlyContinue | Measure-Object).Count; exit 0")
readonly PRE_EXISTING_CHROME_COUNT

case "${1:-}" in
  '') run_mode=full ;;
  --quick) run_mode=quick ;;
  --drive) run_mode=drive ;;
  --teardown) run_mode=teardown ;;
  --devtools-proof) run_mode=devtools-proof ;;
  --concurrency) run_mode=concurrency ;;
  --resolver-failure) run_mode=resolver-failure ;;
  --mcp-teardown) run_mode=mcp-teardown ;;
  *)
    usage
    exit 64
    ;;
esac

case "$run_mode" in
  quick)
    run_quick_mode
    ;;
  drive)
    run_drive_mode
    ;;
  teardown)
    run_teardown_mode
    ;;
  devtools-proof)
    run_devtools_proof_mode
    ;;
  concurrency)
    run_concurrency_mode
    ;;
  resolver-failure)
    run_resolver_failure_mode
    ;;
  mcp-teardown)
    run_mcp_teardown_mode
    ;;
  full)
    run_drive_mode
    run_teardown_mode
    run_devtools_proof_mode
    run_concurrency_mode
    run_resolver_failure_mode
    run_mcp_teardown_mode
    ;;
esac
