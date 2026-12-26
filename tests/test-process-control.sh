#!/usr/bin/env bash
#
# Scripted, re-runnable leak-proof integration test across bin/win-launch,
# bin/win-query, bin/win-kill for winver.exe and charmap.exe. Both are multi-instance:
# every launch is its own process, so the test only ever kills what it started. (Windows 11
# Notepad is single-instance and tabbed, which is why it is no longer a target.)
#
# The full (no-flag) mode runs TWO complete launch->query->kill->verify-absent cycles
# for both targets in a single WSL session -- expect ~30-60s runtime (host-bound Windows
# process launch/settle/kill); do not
# wrap it in a shorter timeout.
#
# --stress [N] repeats the charmap.exe cycle (default N=8) and checks after every iteration
# that no extra charmap process was left behind.

set -u
set -o pipefail

usage() {
  printf 'Usage: tests/test-process-control.sh [--single-cycle|--launch|--query|--kill|--stress [N]|--ampersand|--ampersand-red|--start-time|--handoff]\n' >&2
}

fail_case() {
  printf 'FAIL %s: %s\n' "$1" "$2" >&2
  exit 1
}

if (( $# > 2 )); then
  usage
  exit 64
fi

if ! repo_root=$(cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P); then
  fail_case setup 'could not resolve repository root'
fi
readonly repo_root

readonly WIN_LAUNCH="$repo_root/bin/win-launch"
readonly WIN_QUERY="$repo_root/bin/win-query"
readonly WIN_KILL="$repo_root/bin/win-kill"
readonly WIN_PWSH="$repo_root/bin/win-pwsh"
readonly WINVER='/mnt/c/Windows/System32/winver.exe'
readonly CHARMAP='/mnt/c/Windows/System32/charmap.exe'

for required_path in \
  "$WIN_LAUNCH" \
  "$WIN_QUERY" \
  "$WIN_KILL" \
  "$WIN_PWSH" \
  /usr/bin/jq \
  /usr/bin/mktemp
do
  [[ -x "$required_path" ]] ||
    fail_case setup "required executable is missing or unusable: $required_path"
done

# ---------------------------------------------------------------------------
# Ampersand-corruption regression: bin/win-launch must deliver a literal & byte-exact
# ---------------------------------------------------------------------------
#
# Both modes below are fully hermetic. They point bin/win-launch's
# WIN_LAUNCH_PWSH_OVERRIDE seam at a capture stub, so the composed PowerShell script is
# written to a file instead of being handed to Windows: no Windows binary runs, no port is
# opened, no browser starts, and neither winver.exe nor notepad.exe is involved. That is why
# neither mode appears in this file's top-level prerequisite list of Windows executables.
#
#   --ampersand      GREEN. Asserts the live bin/win-launch round-trips & byte-exact in both
#                    the target path and the arguments, leaks zero placeholder tokens, keeps
#                    the PowerShell single-quote escaping convention, and rejects a
#                    sentinel-token collision with exit 64 instead of corrupting silently.
#   --ampersand-red  RED proof. Materializes the PRE-FIX source read-only from git's object
#                    store (HEAD:bin/win-launch) into a temp dir and asserts the SPECIFIC
#                    corruption signature -- a placeholder token sitting exactly where
#                    an ampersand belonged -- never a bare "it exited nonzero", which could
#                    pass for an unrelated reason. It reads the object store only and runs no
#                    worktree-, index-, or stash-mutating git command: a snapshot-and-restore
#                    approach was measured to be silently destructive here, because snapshotting
#                    an already-clean file is a no-op that still exits 0, so its paired restore
#                    acts on unrelated content.
#
# --ampersand-red is deliberately NOT part of the default combined run: it is a one-shot proof
# that legitimately SKIPs once the fix is at HEAD, and burying a SKIP inside the default suite
# would hide whether it ever really ran.

readonly AMP_TARGET_BASENAME='amp&target.exe'
readonly AMP_URL_ARG='http://example.invalid/p?a=1&b=2&c=100%25&d=a+b'
readonly AMP_QUOTE_ARG="it's a test"

amp_workspace=
amp_red_dir=
amp_capture_file=
amp_windows_target=
amp_launch_status=0
declare -a amp_tokens=()

cleanup_amp_workspace() {
  [[ -z "${amp_workspace:-}" ]] || /usr/bin/rm -rf -- "$amp_workspace" 2>/dev/null || :
  amp_workspace=
}

cleanup_amp_red_dir() {
  [[ -z "${amp_red_dir:-}" ]] || /usr/bin/rm -rf -- "$amp_red_dir" 2>/dev/null || :
  amp_red_dir=
}

# amp_read_tokens case_name launch_bin
# Reads the placeholder token literals out of the target script's own heredoc instead of
# retyping them here, so a future rename of either token cannot silently make these
# assertions vacuous. Exactly two are expected; anything else is a hard failure rather than
# a quietly-empty token list.
amp_read_tokens() {
  local case_name=$1
  local launch_bin=$2

  amp_tokens=()
  mapfile -t amp_tokens < <(
    /usr/bin/grep -oE '__[A-Z0-9_]+__' "$launch_bin" | LC_ALL=C sort -u
  )

  if (( ${#amp_tokens[@]} != 2 )); then
    printf 'Extracted tokens: %s\n' "${amp_tokens[*]:-<none>}" >&2
    fail_case "$case_name" \
      "expected exactly 2 placeholder tokens in $launch_bin, found ${#amp_tokens[@]}"
  fi
}

# amp_contains_token_between haystack prefix suffix
# True when haystack contains prefix<token>suffix for either extracted placeholder token --
# the positive corruption signature (a token sitting exactly where an & belonged).
amp_contains_token_between() {
  local haystack=$1
  local prefix=$2
  local suffix=$3
  local token

  for token in "${amp_tokens[@]}"; do
    if [[ "$haystack" == *"$prefix$token$suffix"* ]]; then
      return 0
    fi
  done
  return 1
}

# amp_run_fixture case_name launch_bin [launch_args...]
# Builds a fresh hermetic fixture in its own workspace and runs launch_bin against it with
# WIN_LAUNCH_PWSH_OVERRIDE pointed at a capture stub. Sets amp_capture_file,
# amp_windows_target, and amp_launch_status for the caller to assert against. GREEN and RED
# both call this, so both assert against a byte-identical fixture.
amp_run_fixture() {
  local case_name=$1
  local launch_bin=$2
  shift 2
  local target
  local stub

  cleanup_amp_workspace
  if ! amp_workspace=$(/usr/bin/mktemp -d /tmp/test-ampersand.XXXXXX); then
    fail_case "$case_name" 'could not create the ampersand fixture workspace'
  fi

  target="$amp_workspace/$AMP_TARGET_BASENAME"
  stub="$amp_workspace/win-pwsh-capture-stub"
  amp_capture_file="$amp_workspace/composed-script.txt"

  # The target is never executed -- bin/win-launch only requires -x plus a successful
  # wslpath -w translation -- so an empty, executable file is a complete fixture.
  : >"$target" || fail_case "$case_name" 'could not create the ampersand fixture target'
  chmod +x "$target" || fail_case "$case_name" 'could not mark the fixture target executable'

  if ! amp_windows_target=$(/usr/bin/wslpath -w -- "$target"); then
    fail_case "$case_name" 'could not translate the fixture target to Windows form'
  fi

  cat >"$stub" <<'AMP_STUB'
#!/usr/bin/env bash
#
# Capture stub standing in for bin/win-pwsh. Appends the composed PowerShell script it was
# handed to the capture file, then prints a canned, schema-valid three-key envelope whose
# .stdout is a schema-valid identity JSON, so bin/win-launch's own envelope validation,
# identity validation, and jq merge all succeed and it exits 0. Windows is never contacted.
set -u

capture=${WIN_LAUNCH_AMP_CAPTURE:?capture file path was not provided}
prev=
for arg in "$@"; do
  if [[ "$prev" == "-Command" ]]; then
    printf '%s' "$arg" >>"$capture"
  fi
  prev=$arg
done

printf '%s\n' '{"stdout":"{\"pid\":424242,\"image_name\":\"amp-capture-stub.exe\",\"start_time\":\"2026-08-23T00:00:00.0000000Z\",\"window_title\":\"\"}\n","stderr":"","exit_code":0}'
AMP_STUB
  chmod +x "$stub" || fail_case "$case_name" 'could not mark the capture stub executable'

  amp_launch_status=0
  WIN_LAUNCH_AMP_CAPTURE="$amp_capture_file" \
  WIN_LAUNCH_PWSH_OVERRIDE="$stub" \
    "$launch_bin" "$target" "$@" \
    >"$amp_workspace/launch.stdout" 2>"$amp_workspace/launch.stderr" ||
    amp_launch_status=$?
}

# amp_require_capture case_name
# A missing capture file means the stub was bypassed -- i.e. a real Windows call happened and
# the mode is no longer hermetic. Fail; never report a pass.
amp_require_capture() {
  local case_name=$1

  [[ -f "$amp_capture_file" ]] || {
    [[ ! -f "${amp_workspace:-}/launch.stderr" ]] || /usr/bin/cat "$amp_workspace/launch.stderr" >&2
    fail_case "$case_name" \
      'the capture stub was never invoked -- the override seam did not take effect, so a real Windows call may have occurred'
  }
}

run_ampersand_mode() {
  local captured
  local token
  local collision_arg

  [[ -x /usr/bin/wslpath ]] ||
    fail_case ampersand 'required executable is missing or unusable: /usr/bin/wslpath'

  amp_read_tokens ampersand "$WIN_LAUNCH"
  amp_run_fixture ampersand "$WIN_LAUNCH" "$AMP_URL_ARG" "$AMP_QUOTE_ARG"

  if (( amp_launch_status != 0 )); then
    /usr/bin/cat "$amp_workspace/launch.stderr" >&2 || :
    fail_case ampersand \
      "bin/win-launch exited $amp_launch_status against the hermetic fixture"
  fi
  amp_require_capture ampersand

  captured=$(/usr/bin/cat "$amp_capture_file")

  # Test 1 -- argument round-trip.
  if [[ "$captured" != *"$AMP_URL_ARG"* ]]; then
    printf 'Composed script: %s\n' "$captured" >&2
    fail_case ampersand 'the ampersand-bearing argument did not survive byte-exact'
  fi

  # Test 2 -- target-path round-trip.
  if [[ "$captured" != *"$amp_windows_target"* ]]; then
    printf 'Composed script: %s\nExpected target: %s\n' "$captured" "$amp_windows_target" >&2
    fail_case ampersand 'the ampersand-bearing target path did not survive byte-exact'
  fi

  # Test 3 -- zero placeholder leakage.
  for token in "${amp_tokens[@]}"; do
    if [[ "$captured" == *"$token"* ]]; then
      printf 'Composed script: %s\n' "$captured" >&2
      fail_case ampersand "the composed script still contains the placeholder token $token"
    fi
  done

  # Test 4 -- the PowerShell single-quote escaping convention did not regress.
  if [[ "$captured" != *"'it''s a test'"* ]]; then
    printf 'Composed script: %s\n' "$captured" >&2
    fail_case ampersand 'the single-quote doubling escape convention regressed'
  fi

  # Test 4b -- the typographic quotes PowerShell also treats as delimiters are doubled too.
  local q
  for q in $'\xe2\x80\x98' $'\xe2\x80\x99' $'\xe2\x80\x9a' $'\xe2\x80\x9b'; do
    amp_run_fixture ampersand-quote "$WIN_LAUNCH" "a${q}b"
    amp_require_capture ampersand-quote
    /usr/bin/grep -Fq -- "'a$q${q}b'" "$amp_capture_file" ||
      fail_case ampersand "typographic quote $(printf '%q' "$q") was not doubled"
  done

  # Test 5 -- a sentinel-token collision in caller input fails loudly, never silently.
  collision_arg="PRE${amp_tokens[0]}POST"
  amp_run_fixture ampersand-collision "$WIN_LAUNCH" "$collision_arg"
  if (( amp_launch_status != 64 )); then
    /usr/bin/cat "$amp_workspace/launch.stderr" >&2 || :
    fail_case ampersand \
      "a sentinel-token collision exited $amp_launch_status, expected 64"
  fi

  printf 'PASS ampersand (argument + target round-trip, zero placeholder leakage, escaping intact, collision rejected)\n'
}

run_ampersand_red_mode() {
  local red_launch
  local captured

  [[ -x /usr/bin/git ]] ||
    fail_case ampersand-red 'required executable is missing or unusable: /usr/bin/git'
  [[ -x /usr/bin/wslpath ]] ||
    fail_case ampersand-red 'required executable is missing or unusable: /usr/bin/wslpath'

  cleanup_amp_red_dir
  if ! amp_red_dir=$(/usr/bin/mktemp -d /tmp/test-ampersand-red.XXXXXX); then
    fail_case ampersand-red 'could not create the pre-fix source directory'
  fi
  red_launch="$amp_red_dir/win-launch"

  if ! (cd -- "$repo_root" && /usr/bin/git show HEAD:bin/win-launch) >"$red_launch"; then
    fail_case ampersand-red 'could not materialize bin/win-launch from the git object store'
  fi
  chmod +x "$red_launch" ||
    fail_case ampersand-red 'could not mark the pre-fix source executable'

  # Precondition 1 -- the override seam must already be at HEAD. Without it the temp copy
  # would ignore the capture stub and make a real Windows call, breaking hermeticity during
  # the very command meant to prove the fix.
  if ! /usr/bin/grep -Fq 'WIN_LAUNCH_PWSH_OVERRIDE' "$red_launch"; then
    fail_case ampersand-red \
      'HEAD:bin/win-launch carries no WIN_LAUNCH_PWSH_OVERRIDE seam -- commit the seam before running the RED proof'
  fi

  # Precondition 2 -- once the fix is at HEAD there is no longer a defect to reproduce.
  # SKIP cleanly rather than rotting into a guaranteed failure.
  if /usr/bin/grep -Fq 'splice_literal' "$red_launch"; then
    printf 'SKIP ampersand-red (fix already at HEAD; RED evidence recorded in the SUMMARY)\n'
    return 0
  fi

  amp_read_tokens ampersand-red "$red_launch"
  amp_run_fixture ampersand-red "$red_launch" "$AMP_URL_ARG" "$AMP_QUOTE_ARG"

  # Precondition 3 -- the stub was actually used, so no real Windows call occurred.
  amp_require_capture ampersand-red

  captured=$(/usr/bin/cat "$amp_capture_file")

  # Positive corruption signature, argument side.
  if ! amp_contains_token_between "$captured" 'a=1' 'b=2'; then
    printf 'Composed script: %s\n' "$captured" >&2
    fail_case ampersand-red \
      'the pre-fix source did not reproduce the ampersand argument corruption signature'
  fi
  if [[ "$captured" == *'a=1&b=2'* ]]; then
    printf 'Composed script: %s\n' "$captured" >&2
    fail_case ampersand-red \
      'the pre-fix source delivered the argument intact -- the corruption did not reproduce'
  fi

  # Positive corruption signature, target-path side.
  if ! amp_contains_token_between "$captured" 'amp' 'target.exe'; then
    printf 'Composed script: %s\n' "$captured" >&2
    fail_case ampersand-red \
      'the pre-fix source did not reproduce the ampersand target-path corruption signature'
  fi
  if [[ "$captured" == *"$AMP_TARGET_BASENAME"* ]]; then
    printf 'Composed script: %s\n' "$captured" >&2
    fail_case ampersand-red \
      'the pre-fix source delivered the target path intact -- the corruption did not reproduce'
  fi

  printf 'RED-PROOF evidence (corrupted lines of the pre-fix composed script):\n'
  # shellcheck disable=SC2016  # $targetPath/$extraArgs are literal PowerShell variable names
  /usr/bin/grep -E '^\$(targetPath|extraArgs) = ' "$amp_capture_file" || :
  printf 'PASS ampersand-red (ampersand corruption signature reproduced against HEAD:bin/win-launch)\n'
}

# --start-time (hermetic): bin/win-kill must accept only a whole UTC round-trip timestamp and
# reject anything else with exit 64 before bin/win-pwsh is ever invoked. WIN_KILL_PWSH_OVERRIDE
# points it at a capture stub, so no process is looked up or killed.
run_start_time_mode() {
  local stub capture value status
  cleanup_amp_workspace
  amp_workspace=$(/usr/bin/mktemp -d /tmp/test-start-time.XXXXXX) ||
    fail_case start-time 'could not create the fixture workspace'
  stub="$amp_workspace/win-pwsh-stub"
  capture="$amp_workspace/composed.txt"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
printf '%s' "$2" >>"$WK_CAPTURE"
printf '%s\n' '{"stdout":"{\"killed\":false,\"reason\":\"not_found\"}","stderr":"","exit_code":4}'
STUB
  chmod +x "$stub" || fail_case start-time 'could not mark the stub executable'

  for value in \
    '2026-08-16T04:28:56.7213930Z&' \
    '2026-08-16T04:28:56&x' \
    "2026-08-16T04:28:56Z'; exit 0; '" \
    $'2026-08-16T04:28:56Z\nx' \
    '2026-08-16T04:28:56.7213930'
  do
    status=0
    WK_CAPTURE="$capture" WIN_KILL_PWSH_OVERRIDE="$stub" \
      "$WIN_KILL" --pid 2147483647 --image-name none.exe --start-time "$value" >/dev/null 2>&1 || status=$?
    (( status == 64 )) || fail_case start-time "value $(printf '%q' "$value") exited $status, expected 64"
    [[ ! -e "$capture" ]] || fail_case start-time "value $(printf '%q' "$value") reached bin/win-pwsh"
  done

  status=0
  WK_CAPTURE="$capture" WIN_KILL_PWSH_OVERRIDE="$stub" \
    "$WIN_KILL" --pid 2147483647 --image-name none.exe --start-time '2026-08-16T04:28:56.7213930Z' >/dev/null 2>&1 || status=$?
  (( status == 4 )) || fail_case start-time "valid timestamp exited $status, expected 4 from the stub"
  /usr/bin/grep -Fq "\$expectedStart = '2026-08-16T04:28:56.7213930Z'" "$capture" ||
    fail_case start-time 'valid timestamp did not reach the composed script byte-exact'
  printf 'PASS start-time\n'
}

# tracked_processes holds one "pid|image_name|start_time" entry per process this script has
# launched but not yet confirmed dead. cleanup_tracked_processes (registered as an EXIT trap
# below) is the leak-safety net for a failed assertion mid-run -- it always kills by the exact
# tracked tuple via bin/win-kill, never a bare PID or /IM-based kill.
declare -a tracked_processes=()

cleanup_tracked_processes() {
  local entry
  local pid
  local image_name
  local start_time

  for entry in "${tracked_processes[@]}"; do
    [[ -n "$entry" ]] || continue
    IFS='|' read -r pid image_name start_time <<<"$entry"
    "$WIN_KILL" --pid "$pid" --image-name "$image_name" --start-time "$start_time" \
      >/dev/null 2>&1 || :
  done
}
trap 'cleanup_tracked_processes; cleanup_amp_workspace; cleanup_amp_red_dir' EXIT

untrack_process() {
  local entry=$1
  local kept=()
  local item

  for item in "${tracked_processes[@]}"; do
    [[ "$item" == "$entry" ]] || kept+=("$item")
  done
  tracked_processes=("${kept[@]}")
}

require_launch_envelope() {
  local case_name=$1
  local envelope=$2

  if ! /usr/bin/jq -e \
      'type == "object" and
       (keys | sort == ["exit_code","image_name","pid","start_time","stderr","stdout","window_title"]) and
       (.pid | type == "number") and
       (.image_name | type == "string" and length > 0) and
       (.start_time | type == "string" and length > 0)' \
      <<<"$envelope" >/dev/null
  then
    printf 'Captured output: %s\n' "$envelope" >&2
    fail_case "$case_name" 'launch output is not the expected envelope+identity shape'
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
# Runs a bin/win-pwsh command expected to print a single non-negative integer to stdout
# (e.g. a Measure-Object|Select -ExpandProperty Count pipeline) and echoes that integer.
# Callers MUST end powershell_command with '; exit 0' -- confirmed live, pwsh.exe's own exit
# code reflects PowerShell's automatic $? (last-command-succeeded) variable when no explicit
# exit is given, and Get-Process -ErrorAction SilentlyContinue against zero matches still sets
# $? to False (the display is suppressed, but the non-terminating error still taints $?),
# which would otherwise make a correct zero-count result look like a win-pwsh failure.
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

# process_count case_name process_name: live processes of that name right now. The operator may
# have their own open, so leak checks compare against the count taken before this run launched.
process_count() {
  win_pwsh_int_count "$1" \
    "Get-Process -Name $2 -ErrorAction SilentlyContinue | Measure-Object | Select-Object -ExpandProperty Count; exit 0"
}

assert_process_count() {
  local case_name=$1
  local process_name=$2
  local expected=$3
  local count

  count=$(process_count "$case_name" "$process_name") || exit 1
  (( count == expected )) ||
    fail_case "$case_name" "expected $expected $process_name process(es), found $count"
}

# run_cycle case_name target_path
# One full launch -> query(found) -> kill -> query(absent) cycle against target_path, using
# the resolved real pid/image_name/start_time at every step (never the launch argv target name).
run_cycle() {
  local case_name=$1
  local target_path=$2
  local launch_envelope
  local launch_status
  local pid
  local image_name
  local start_time
  local query_envelope
  local query_status
  local query_image
  local kill_envelope
  local kill_status
  local recheck_envelope

  launch_envelope=$("$WIN_LAUNCH" "$target_path")
  launch_status=$?
  if (( launch_status != 0 )); then
    check_interop_denial "$case_name" "${launch_envelope:-{\}}"
    printf 'Captured output: %s\n' "${launch_envelope:-<empty>}" >&2
    fail_case "$case_name" 'launch failed'
  fi
  require_launch_envelope "$case_name" "$launch_envelope"

  pid=$(/usr/bin/jq -r '.pid' <<<"$launch_envelope")
  image_name=$(/usr/bin/jq -r '.image_name' <<<"$launch_envelope")
  start_time=$(/usr/bin/jq -r '.start_time' <<<"$launch_envelope")

  tracked_processes+=("$pid|$image_name|$start_time")

  query_envelope=$("$WIN_QUERY" --pid "$pid")
  query_status=$?
  if (( query_status != 0 )); then
    printf 'Query output: %s\n' "$query_envelope" >&2
    fail_case "$case_name" "query after launch did not find pid $pid (exit $query_status)"
  fi
  if ! /usr/bin/jq -e '.found == true and ((.processes | length) == 1)' \
      <<<"$query_envelope" >/dev/null 2>&1
  then
    printf 'Query output: %s\n' "$query_envelope" >&2
    fail_case "$case_name" 'query after launch did not report exactly one found process'
  fi

  query_image=$(/usr/bin/jq -r '.processes[0].image_name' <<<"$query_envelope")
  if [[ "${query_image,,}" != "${image_name,,}" ]]; then
    printf 'launch image_name=%s query image_name=%s\n' "$image_name" "$query_image" >&2
    fail_case "$case_name" \
      'query-reported image_name does not match the launch-reported image_name (case-insensitive)'
  fi

  kill_envelope=$("$WIN_KILL" --pid "$pid" --image-name "$image_name" --start-time "$start_time")
  kill_status=$?
  if (( kill_status != 0 )); then
    printf 'Kill output: %s\n' "$kill_envelope" >&2
    fail_case "$case_name" "kill failed for pid $pid (exit $kill_status)"
  fi
  if ! /usr/bin/jq -e '.killed == true' <<<"$kill_envelope" >/dev/null 2>&1; then
    printf 'Kill output: %s\n' "$kill_envelope" >&2
    fail_case "$case_name" 'kill did not report killed:true'
  fi

  recheck_envelope=$("$WIN_QUERY" --pid "$pid")
  if ! /usr/bin/jq -e '.found == false and (.processes == [])' \
      <<<"$recheck_envelope" >/dev/null 2>&1
  then
    printf 'Recheck output: %s\n' "$recheck_envelope" >&2
    fail_case "$case_name" 'post-kill query did not report found:false/empty processes'
  fi

  untrack_process "$pid|$image_name|$start_time"

  printf 'PASS %s (%s -> pid=%s)\n' "$case_name" "$target_path" "$pid"
}

# --handoff: only the named single-instance programs (firefox.exe, notepad.exe) may report a
# hand-off (handed_off:true, no identity to kill) when they exit 0 beside a running instance.
# Every other program, a nonzero exit or no running instance stays exit 5. The named cases shadow
# the process cmdlets in the real PowerShell, so no browser or editor is started; ping.exe is the
# real-process case: the long-running instance is one this test starts.
run_handoff_shadow_cases() {
  local stub name running code want status out

  cleanup_amp_workspace
  amp_workspace=$(/usr/bin/mktemp -d /tmp/test-handoff.XXXXXX) ||
    fail_case handoff 'could not create the fixture workspace'
  stub="$amp_workspace/win-pwsh-shadow"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
shadow="function Start-Process { param(\$FilePath,\$ArgumentList,[switch]\$PassThru) [pscustomobject]@{ Id = 999999; Handle = 0; HasExited = \$true; ExitCode = $HO_EXIT } }
function Get-CimInstance { [CmdletBinding()] param(\$ClassName,\$Filter) if (-not \$Filter -and $HO_RUNNING) { [pscustomobject]@{ Name = '$HO_NAME'; ProcessId = 1; ParentProcessId = 0 } } }"
exec "$HO_PWSH" -Command "$shadow"$'\n'"$2"
STUB
  chmod +x "$stub" || fail_case handoff 'could not mark the shadow stub executable'

  while read -r name running code want arg; do
    : >"$amp_workspace/$name"
    chmod +x "$amp_workspace/$name"
    status=0
    out=$(HO_PWSH="$WIN_PWSH" HO_NAME="$name" HO_RUNNING="\$$running" HO_EXIT="$code" \
      WIN_LAUNCH_PWSH_OVERRIDE="$stub" "$WIN_LAUNCH" "$amp_workspace/$name" ${arg:+"$arg"} </dev/null 2>/dev/null) || status=$?
    (( status == want )) ||
      fail_case handoff "$name running=$running exit=$code arg=$arg exited $status, expected $want: ${out:0:300}"
    if (( want == 0 )); then
      /usr/bin/jq -e '.handed_off == true and .pid == null and .start_time == null' <<<"$out" >/dev/null ||
        fail_case handoff "unexpected hand-off envelope: ${out:0:300}"
    fi
  done <<'CASES'
firefox.exe true 0 0
Notepad.exe true 0 0
cmd.exe true 0 5
firefox.exe false 0 5
firefox.exe true 1 5
firefox.exe true 0 0 https://example.invalid/
firefox.exe true 0 5 --version
firefox.exe true 0 5 -v
firefox.exe true 0 5 --help
CASES
}

run_handoff_mode() {
  local ping='/mnt/c/Windows/System32/PING.EXE'
  local out status holder pid image_name start_time

  run_handoff_shadow_cases
  assert_process_count handoff-precheck ping 0

  status=0
  out=$("$WIN_LAUNCH" "$ping" -n 1 localhost 2>/dev/null) || status=$?
  (( status == 5 )) ||
    fail_case handoff "quick exit with no running instance exited $status, expected 5: ${out:0:300}"

  holder=$("$WIN_LAUNCH" "$ping" -n 90 localhost) || fail_case handoff 'could not start the holder process'
  require_launch_envelope handoff-holder "$holder"
  pid=$(/usr/bin/jq -r '.pid' <<<"$holder")
  image_name=$(/usr/bin/jq -r '.image_name' <<<"$holder")
  start_time=$(/usr/bin/jq -r '.start_time' <<<"$holder")
  tracked_processes+=("$pid|$image_name|$start_time")

  status=0
  out=$("$WIN_LAUNCH" "$ping" -n 1 localhost 2>/dev/null) || status=$?
  (( status == 5 )) ||
    fail_case handoff "quick exit 0 beside a running ping.exe exited $status, expected 5: ${out:0:300}"

  status=0
  "$WIN_LAUNCH" "$ping" -n 1 -w 1 no-such-host.invalid >/dev/null 2>&1 || status=$?
  (( status == 5 )) || fail_case handoff "nonzero quick exit beside a running instance exited $status, expected 5"

  "$WIN_KILL" --pid "$pid" --image-name "$image_name" --start-time "$start_time" >/dev/null ||
    fail_case handoff 'could not kill the holder process'
  untrack_process "$pid|$image_name|$start_time"
  printf 'PASS handoff\n'
}

# run_single_mode: one smoke pass over both targets (winver first, notepad after its
# pre-flight guard) -- used by --single-cycle.
run_single_mode() {
  run_cycle single-cycle-winver "$WINVER"
  run_cycle single-cycle-charmap "$CHARMAP"
}

# run_full_mode: two complete launch->query->kill->verify-absent
# cycles for both targets in a single WSL session, then a cross-check by process name that
# neither target left anything behind.
run_full_mode() {
  local winver_before charmap_before

  # The hermetic ampersand round-trip check runs first: it needs no Windows process at all, so
  # a regression there is reported in under a second instead of after a ~60s launch cycle.
  run_ampersand_mode
  run_start_time_mode
  run_handoff_mode

  winver_before=$(process_count full-precheck-winver winver) || exit 1
  charmap_before=$(process_count full-precheck-charmap charmap) || exit 1

  run_cycle full-cycle1-winver "$WINVER"
  run_cycle full-cycle1-charmap "$CHARMAP"
  run_cycle full-cycle2-winver "$WINVER"
  run_cycle full-cycle2-charmap "$CHARMAP"

  assert_process_count full-final-check-winver winver "$winver_before"
  assert_process_count full-final-check-charmap charmap "$charmap_before"

  printf 'PASS full (2 cycles x 2 targets, zero leaks)\n'
}

run_stress_mode() {
  local iterations=$1
  local i before

  before=$(process_count stress-precheck charmap) || exit 1

  for (( i = 1; i <= iterations; i++ )); do
    run_cycle "stress-$i" "$CHARMAP"
    assert_process_count "stress-$i-check" charmap "$before"
  done

  printf 'PASS stress (%s/%s iterations, zero leaks)\n' "$iterations" "$iterations"
}

stress_iterations=8

case "${1:-}" in
  '') run_mode=full ;;
  --launch) run_mode=launch ;;
  --query) run_mode=query ;;
  --kill) run_mode=kill ;;
  --single-cycle) run_mode=single ;;
  --ampersand) run_mode=ampersand ;;
  --start-time) run_mode=start-time ;;
  --handoff) run_mode=handoff ;;
  --ampersand-red) run_mode=ampersand-red ;;
  --stress)
    run_mode=stress
    if [[ -n "${2:-}" ]]; then
      if [[ ! "$2" =~ ^[0-9]+$ ]] || (( 10#$2 < 1 )); then
        usage
        exit 64
      fi
      stress_iterations=$((10#$2))
    fi
    ;;
  *)
    usage
    exit 64
    ;;
esac

if [[ "$run_mode" != stress && -n "${2:-}" ]]; then
  usage
  exit 64
fi

case "$run_mode" in
  launch)
    run_cycle launch "$WINVER"
    ;;
  query)
    run_cycle query "$WINVER"
    ;;
  kill)
    run_cycle kill "$WINVER"
    ;;
  single)
    run_single_mode
    ;;
  full)
    run_full_mode
    ;;
  stress)
    run_stress_mode "$stress_iterations"
    ;;
  ampersand)
    run_ampersand_mode
    ;;
  start-time)
    run_start_time_mode
    ;;
  handoff)
    run_handoff_mode
    ;;
  ampersand-red)
    run_ampersand_red_mode
    ;;
esac
