#!/usr/bin/env bash
#
# Hermetic regression harness for bin/win-open-url. Every mode uses the
# WIN_OPEN_URL_PWSH_OVERRIDE and WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE seams to run the REAL
# bin/win-open-url code path against a capture stub -- never a real pwsh.exe/powershell.exe
# process, never a real browser tab. A missing capture file for any mode that expected one to
# be written means the override seam did not take effect -- that is treated as a hard FAIL,
# never a silent PASS.

set -u
set -o pipefail

usage() {
  printf 'Usage: tests/test-open-url.sh [--delivery|--escaping|--scheme-gate|--cwd-cmdlet|--discovery|--help-contract|--failure-reasons|--quote-breakout]\n' >&2
}

fail_case() {
  printf 'FAIL %s: %s\n' "$1" "$2" >&2
  exit 1
}

if (( $# > 1 )); then
  usage
  exit 64
fi

case "${1:-}" in
  '') run_mode=all ;;
  --delivery) run_mode=delivery ;;
  --escaping) run_mode=escaping ;;
  --scheme-gate) run_mode=scheme-gate ;;
  --discovery) run_mode=discovery ;;
  --cwd-cmdlet) run_mode=cwd-cmdlet ;;
  --help-contract) run_mode=help-contract ;;
  --failure-reasons) run_mode=failure-reasons ;;
  --quote-breakout) run_mode=quote-breakout ;;
  *)
    usage
    exit 64
    ;;
esac

if ! repo_root=$(cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P); then
  fail_case setup 'could not resolve repository root'
fi
readonly repo_root

readonly WIN_OPEN_URL="$repo_root/bin/win-open-url"

for required_path in \
  "$WIN_OPEN_URL" \
  /usr/bin/jq \
  /usr/bin/mktemp
do
  [[ -x "$required_path" ]] ||
    fail_case setup "required executable is missing or unusable: $required_path"
done

# require_envelope case_name envelope
# Asserts envelope is the {opened:bool,reason:string,...} shape bin/win-open-url documents --
# structured like tests/test-invocation.sh:53-68's require_envelope(), but matching this
# primitive's own field names rather than the {stdout,stderr,exit_code} wrapper shape.
require_envelope() {
  local case_name=$1
  local envelope=$2

  if ! /usr/bin/jq -e \
      'type == "object" and
       (.opened | type == "boolean") and
       (.reason | type == "string")' \
      <<<"$envelope" >/dev/null
  then
    printf 'Captured output: %s\n' "$envelope" >&2
    fail_case "$case_name" 'wrapper output is not the {opened,reason,...} envelope shape'
  fi
}

# ---------------------------------------------------------------------------------------------
# Shared fixtures: a capture stub standing in for bin/win-pwsh, plus a synthetic /proc/mounts
# fixture -- reused by every mode in this file so no mode re-derives its own shape.
# ---------------------------------------------------------------------------------------------

wou_workspace=

cleanup_wou_workspace() {
  [[ -z "${wou_workspace:-}" ]] || /usr/bin/rm -rf -- "$wou_workspace" 2>/dev/null || :
  wou_workspace=
}
trap cleanup_wou_workspace EXIT

# wou_new_workspace case_name
# Tears down any previous workspace and creates a fresh private temp directory, setting
# wou_workspace. Every run_*_mode function calls this first.
wou_new_workspace() {
  local case_name=$1

  cleanup_wou_workspace
  if ! wou_workspace=$(/usr/bin/mktemp -d /tmp/test-open-url.XXXXXX); then
    fail_case "$case_name" 'could not create the test workspace'
  fi
}

# wou_write_stub case_name
# Writes the capture stub (standing in for bin/win-pwsh) into $wou_workspace/pwsh-stub and
# echoes its path. The stub distinguishes the registry-check round trip from the
# escape-and-launch round trip by whether the received -Command payload contains the literal
# substring Test-Path, appending the payload to WOU_STUB_REGISTRY_CAPTURE or
# WOU_STUB_LAUNCH_CAPTURE respectively (either may be left unset to skip capturing that
# branch), and additionally appends every raw argv element to WOU_STUB_ARGV_CAPTURE when set.
# Its canned response defaults to a schema-valid, successful envelope for either branch;
# WOU_STUB_REGISTRY_STDOUT/_STDERR/_EXIT and WOU_STUB_LAUNCH_STDOUT/_STDERR/_EXIT override the
# per-branch response fields. Never touches a real Windows process.
wou_write_stub() {
  local case_name=$1
  local stub="$wou_workspace/pwsh-stub"

  cat >"$stub" <<'WOU_STUB'
#!/usr/bin/env bash
set -u

argv_capture=${WOU_STUB_ARGV_CAPTURE:-}
if [[ -n "$argv_capture" ]]; then
  for arg in "$@"; do
    printf '%s\n' "$arg" >>"$argv_capture"
  done
fi

prev=
command_payload=
for arg in "$@"; do
  if [[ "$prev" == '-Command' ]]; then
    command_payload=$arg
  fi
  prev=$arg
done

if [[ "$command_payload" == *'Test-Path'* ]]; then
  [[ -z "${WOU_STUB_REGISTRY_CAPTURE:-}" ]] || printf '%s' "$command_payload" >>"$WOU_STUB_REGISTRY_CAPTURE"
  stdout=${WOU_STUB_REGISTRY_STDOUT-True}
  stderr=${WOU_STUB_REGISTRY_STDERR-}
  exit_code=${WOU_STUB_REGISTRY_EXIT-0}
else
  [[ -z "${WOU_STUB_LAUNCH_CAPTURE:-}" ]] || printf '%s' "$command_payload" >>"$WOU_STUB_LAUNCH_CAPTURE"
  stdout=${WOU_STUB_LAUNCH_STDOUT-}
  stderr=${WOU_STUB_LAUNCH_STDERR-}
  exit_code=${WOU_STUB_LAUNCH_EXIT-0}
fi

/usr/bin/jq -cn --arg stdout "$stdout" --arg stderr "$stderr" --argjson exit_code "$exit_code" \
  '{stdout:$stdout,stderr:$stderr,exit_code:$exit_code}'
WOU_STUB

  chmod +x "$stub" || fail_case "$case_name" 'could not mark the capture stub executable'
  printf '%s' "$stub"
}

# wou_write_mounts_fixture case_name [pwsh_size]
# Builds a synthetic /proc/mounts-shaped file, plus a real backing directory tree under
# $wou_workspace, exposing one drvfs-shaped mount whose PowerShell-5.1 anchor
# (Windows/System32/WindowsPowerShell/v1.0/powershell.exe) has the given byte size --
# 'nonzero' (default, a real PowerShell-5.1-presence signal) or 0 (an App-Execution-Alias
# reparse-point simulation that bin/win-open-url must never falsely accept). The synthetic
# mount always resolves to drive letter C. Echoes the mounts file path.
wou_write_mounts_fixture() {
  local case_name=$1
  local pwsh_size=${2:-nonzero}
  local mount_root="$wou_workspace/mnt-c"
  local anchor_dir="$mount_root/Windows/System32/WindowsPowerShell/v1.0"
  local anchor="$anchor_dir/powershell.exe"
  local mounts_file="$wou_workspace/proc-mounts"

  mkdir -p -- "$anchor_dir" || fail_case "$case_name" 'could not create the fixture anchor directory'

  if [[ "$pwsh_size" == 0 ]]; then
    : >"$anchor" || fail_case "$case_name" 'could not create the zero-byte anchor fixture'
  else
    printf 'synthetic powershell.exe stub content\n' >"$anchor" ||
      fail_case "$case_name" 'could not create the non-zero-byte anchor fixture'
  fi

  printf 'none %s 9p rw,dirsync,relatime,aname=drvfs;path=C:\\;symlinkroot=/mnt/ 0 0\n' "$mount_root" \
    >"$mounts_file" ||
    fail_case "$case_name" 'could not write the synthetic /proc/mounts fixture'

  printf '%s' "$mounts_file"
}

# ---------------------------------------------------------------------------------------------
# --escaping: injection proof. Every sampled payload must survive byte-exact,
# doubled-single-quote-escaped, and unevaluated in the captured launch payload.
# ---------------------------------------------------------------------------------------------

run_escaping_mode() {
  local stub
  local mounts_file
  local -a payload_labels=(
    'backtick'
    'command-substitution'
    'env-var-interpolation'
    'bare-apostrophe'
    'expression-injection'
    'embedded-LF-CRLF'
    'literal-ampersand'
    'typographic-quotes'
  )
  local -a payloads=(
    '`whoami`'
    '$(whoami)'
    '${env:USERNAME}'
    "it's a test"
    "'+(1234*2)+'"
    $'line1\nline2\r\nline3'
    'a&b'
    $'a\xe2\x80\x98b\xe2\x80\x99c\xe2\x80\x9ad\xe2\x80\x9be'
  )
  local idx
  local payload
  local url
  local escaped_url
  local launch_capture
  local envelope
  local status
  local captured
  local quote

  wou_new_workspace escaping
  stub=$(wou_write_stub escaping)
  mounts_file=$(wou_write_mounts_fixture escaping)

  for idx in "${!payloads[@]}"; do
    payload=${payloads[$idx]}
    url="https://example.com/?q=${payload}"
    escaped_url=${url//\'/\'\'}
    for quote in $'\xe2\x80\x98' $'\xe2\x80\x99' $'\xe2\x80\x9a' $'\xe2\x80\x9b'; do
      escaped_url=${escaped_url//"$quote"/"$quote$quote"}
    done

    launch_capture="$wou_workspace/launch-capture-$idx"
    : >"$launch_capture" || fail_case escaping 'could not create the per-payload launch capture file'

    status=0
    envelope=$(
      WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
      WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_file" \
      WOU_STUB_LAUNCH_CAPTURE="$launch_capture" \
        "$WIN_OPEN_URL" "$url"
    ) || status=$?

    if (( status != 0 )); then
      printf 'Envelope: %s\n' "$envelope" >&2
      fail_case escaping \
        "payload ${payload_labels[$idx]} exited $status against a well-formed registered-scheme URL"
    fi
    require_envelope escaping "$envelope"

    [[ -s "$launch_capture" ]] ||
      fail_case escaping \
        "payload ${payload_labels[$idx]}: the launch capture file was never written -- the override seam did not take effect, so a real Windows call may have occurred"

    captured=$(<"$launch_capture")
    if [[ "$captured" != *"$escaped_url"* ]]; then
      printf 'Captured launch payload: %s\nExpected (doubled-quote-escaped): %s\n' "$captured" "$escaped_url" >&2
      fail_case escaping \
        "payload ${payload_labels[$idx]} did not survive byte-exact, doubled-single-quote-escaped, and unevaluated in the captured launch payload"
    fi
  done

  printf 'PASS escaping\n'
}

# --quote-breakout: PowerShell also ends a '...' string at U+2018, U+2019, U+201A and U+201B. The
# composed script runs in the REAL PowerShell with Start-Process shadowed by a printing function,
# so nothing launches. A payload that breaks out prints the computed 42042, which is nowhere in
# the input.
run_quote_breakout_mode() {
  local stub quote url arg output

  wou_new_workspace quote-breakout
  stub="$wou_workspace/pwsh-shadow"
  cat >"$stub" <<'SHADOW'
#!/usr/bin/env bash
body=$2
if [[ "$body" != *Start-Process* ]]; then
  printf '%s\n' '{"stdout":"True","stderr":"","exit_code":0}'
  exit 0
fi
shadow='function Start-Process { param($FilePath,$ArgumentList,$WorkingDirectory,[switch]$PassThru) [Console]::Out.WriteLine("SP_FILE=<" + $FilePath + ">"); foreach ($a in $ArgumentList) { [Console]::Out.WriteLine("SP_ARG=<" + $a + ">") } }'
# WSL interop drops a call now and then (accept4 failed 110): retry only that, never a real result
for _ in 1 2 3 4; do
  out=$("$QB_PWSH" -Command "$shadow"$'\n'"$body")
  [[ "$out" == *"accept4 failed 110"* ]] || break
  sleep 1
done
printf '%s\n' "$out" >>"$QB_CAPTURE"
printf '%s\n' "$out"
SHADOW
  chmod +x "$stub" || fail_case quote-breakout 'could not mark the shadow stub executable'

  for quote in "'" $'\xe2\x80\x98' $'\xe2\x80\x99' $'\xe2\x80\x9a' $'\xe2\x80\x9b'; do
    url="https://example.com/${quote};Write-Output(6*7*1001)#"
    : >"$wou_workspace/open.out"
    QB_PWSH="$repo_root/bin/win-pwsh" QB_CAPTURE="$wou_workspace/open.out" \
      WIN_OPEN_URL_PWSH_OVERRIDE="$stub" "$WIN_OPEN_URL" "$url" >/dev/null 2>&1 || :
    output=$(/usr/bin/jq -r '.stdout' "$wou_workspace/open.out")
    [[ "$output" == "SP_FILE=<$url>" ]] ||
      fail_case quote-breakout "win-open-url, quote $(printf '%q' "$quote"): PowerShell printed $(printf '%q' "${output:0:200}")"

    arg="a${quote});Write-Output(6*7*1001);exit 0#"
    : >"$wou_workspace/launch.out"
    QB_PWSH="$repo_root/bin/win-pwsh" QB_CAPTURE="$wou_workspace/launch.out" \
      WIN_LAUNCH_PWSH_OVERRIDE="$stub" "$repo_root/bin/win-launch" /mnt/c/Windows/System32/PING.EXE "$arg" >/dev/null 2>&1 || :
    output=$(/usr/bin/jq -r '.stdout' "$wou_workspace/launch.out")
    [[ "$output" == *"SP_ARG=<$arg>"* && "$output" != *42042* ]] ||
      fail_case quote-breakout "win-launch, quote $(printf '%q' "$quote"): PowerShell printed $(printf '%q' "${output:0:200}")"
  done

  printf 'PASS quote-breakout\n'
}

# ---------------------------------------------------------------------------------------------
# --scheme-gate: Registered schemes proceed to launch; unregistered/ambiguous/
# scheme-less input is rejected fail-closed, before PowerShell is ever invoked for the
# scheme-less case.
# ---------------------------------------------------------------------------------------------

run_scheme_gate_mode() {
  local stub
  local mounts_file
  local scheme
  local url
  local launch_capture
  local registry_capture
  local envelope
  local status
  local reason
  local ambiguous_label
  local ambiguous_stdout

  wou_new_workspace scheme-gate
  stub=$(wou_write_stub scheme-gate)
  mounts_file=$(wou_write_mounts_fixture scheme-gate)

  # Registered schemes (registry stub returns True): proceed to the launch round trip, exit 0.
  for scheme in https http mailto ms-settings; do
    url="$scheme://example-target"
    [[ "$scheme" == mailto ]] && url='mailto:user@example.com'
    [[ "$scheme" == ms-settings ]] && url='ms-settings:privacy'

    launch_capture="$wou_workspace/launch-capture-$scheme"
    : >"$launch_capture"

    status=0
    envelope=$(
      WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
      WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_file" \
      WOU_STUB_LAUNCH_CAPTURE="$launch_capture" \
      WOU_STUB_REGISTRY_STDOUT='True' \
        "$WIN_OPEN_URL" "$url"
    ) || status=$?

    if (( status != 0 )); then
      printf 'Envelope: %s\n' "$envelope" >&2
      fail_case scheme-gate "registered scheme $scheme did not proceed to launch (exit $status)"
    fi
    require_envelope scheme-gate "$envelope"
    if ! /usr/bin/jq -e '.opened == true and .reason == "ok"' <<<"$envelope" >/dev/null; then
      printf 'Envelope: %s\n' "$envelope" >&2
      fail_case scheme-gate "registered scheme $scheme did not report opened:true reason:ok"
    fi
    [[ -s "$launch_capture" ]] ||
      fail_case scheme-gate "registered scheme $scheme: the launch stub was never invoked"
  done

  # Unregistered scheme (registry stub returns exactly False): exit 64, unregistered_scheme,
  # never reaching the launch round trip.
  registry_capture="$wou_workspace/registry-capture-unregistered"
  launch_capture="$wou_workspace/launch-capture-unregistered"
  : >"$registry_capture"
  : >"$launch_capture"
  status=0
  envelope=$(
    WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
    WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_file" \
    WOU_STUB_REGISTRY_CAPTURE="$registry_capture" \
    WOU_STUB_LAUNCH_CAPTURE="$launch_capture" \
    WOU_STUB_REGISTRY_STDOUT='False' \
      "$WIN_OPEN_URL" 'zzznotascheme://x'
  ) || status=$?
  if (( status != 64 )); then
    printf 'Envelope: %s\n' "$envelope" >&2
    fail_case scheme-gate "unregistered scheme exited $status, expected 64"
  fi
  require_envelope scheme-gate "$envelope"
  reason=$(/usr/bin/jq -r '.reason' <<<"$envelope")
  [[ "$reason" == 'unregistered_scheme' ]] ||
    fail_case scheme-gate "unregistered scheme reason was '$reason', expected 'unregistered_scheme'"
  [[ -s "$registry_capture" ]] ||
    fail_case scheme-gate 'unregistered scheme case never invoked the real registry round trip'
  [[ -s "$launch_capture" ]] &&
    fail_case scheme-gate 'unregistered scheme unexpectedly invoked the launch round trip'

  # Scheme-less input: exit 64, no_scheme, and the registry-check stub is NEVER invoked at all --
  # the "before invoking PowerShell" requirement, not just the exit code. Note
  # 'example.invalid:8080/path' is NOT usable here -- per
  # the RFC-3986-shaped scheme regex bin/win-open-url actually implements, "example.invalid" is
  # itself a syntactically valid scheme token (letters/digits/+/-/. before the colon), so that
  # string is genuinely ambiguous and would hit the unregistered_scheme path, not no_scheme. A
  # string with no colon at all is the unambiguous no-scheme case.
  registry_capture="$wou_workspace/registry-capture-noscheme"
  launch_capture="$wou_workspace/launch-capture-noscheme"
  : >"$registry_capture"
  : >"$launch_capture"
  status=0
  envelope=$(
    WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
    WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_file" \
    WOU_STUB_REGISTRY_CAPTURE="$registry_capture" \
    WOU_STUB_LAUNCH_CAPTURE="$launch_capture" \
      "$WIN_OPEN_URL" 'just-plain-text-no-colon-at-all'
  ) || status=$?
  if (( status != 64 )); then
    printf 'Envelope: %s\n' "$envelope" >&2
    fail_case scheme-gate "scheme-less URL exited $status, expected 64"
  fi
  require_envelope scheme-gate "$envelope"
  reason=$(/usr/bin/jq -r '.reason' <<<"$envelope")
  [[ "$reason" == 'no_scheme' ]] ||
    fail_case scheme-gate "scheme-less URL reason was '$reason', expected 'no_scheme'"
  if [[ -s "$registry_capture" || -s "$launch_capture" ]]; then
    fail_case scheme-gate \
      'the no-scheme case invoked bin/win-pwsh at all -- rejection must come before PowerShell is ever invoked'
  fi

  # Ambiguous registry response (empty stdout, or the literal string "Maybe"): exit 74,
  # registry_check_invalid -- never accept-by-default.
  for ambiguous_label in empty-stdout literal-maybe; do
    case "$ambiguous_label" in
      empty-stdout) ambiguous_stdout='' ;;
      literal-maybe) ambiguous_stdout='Maybe' ;;
    esac

    registry_capture="$wou_workspace/registry-capture-$ambiguous_label"
    launch_capture="$wou_workspace/launch-capture-$ambiguous_label"
    : >"$registry_capture"
    : >"$launch_capture"

    status=0
    envelope=$(
      WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
      WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_file" \
      WOU_STUB_REGISTRY_CAPTURE="$registry_capture" \
      WOU_STUB_LAUNCH_CAPTURE="$launch_capture" \
      WOU_STUB_REGISTRY_STDOUT="$ambiguous_stdout" \
        "$WIN_OPEN_URL" 'https://example.com'
    ) || status=$?

    if (( status != 74 )); then
      printf 'Envelope: %s\n' "$envelope" >&2
      fail_case scheme-gate "ambiguous registry response ($ambiguous_label) exited $status, expected 74"
    fi
    require_envelope scheme-gate "$envelope"
    reason=$(/usr/bin/jq -r '.reason' <<<"$envelope")
    [[ "$reason" == 'registry_check_invalid' ]] ||
      fail_case scheme-gate \
        "ambiguous registry response ($ambiguous_label) reason was '$reason', expected 'registry_check_invalid' -- never accept-by-default"
    [[ -s "$registry_capture" ]] ||
      fail_case scheme-gate "ambiguous registry response ($ambiguous_label) never invoked the real registry round trip"
    [[ -s "$launch_capture" ]] &&
      fail_case scheme-gate "ambiguous registry response ($ambiguous_label) unexpectedly invoked the launch round trip"
  done

  printf 'PASS scheme-gate\n'
}

# ---------------------------------------------------------------------------------------------
# --discovery: live /proc/mounts discovery of the Windows drive and the
# PowerShell-5.1-presence signal, never a hardcoded /mnt/c.
# ---------------------------------------------------------------------------------------------

# wou_write_empty_mounts_fixture case_name
# Builds a synthetic /proc/mounts-shaped file with zero drvfs/9p/virtiofs lines at all (e.g. a
# host with only tmpfs/proc/sysfs mounted) -- the negative case bin/win-open-url must reject
# with exit 69 missing_prerequisite. Echoes the mounts file path.
wou_write_empty_mounts_fixture() {
  local case_name=$1
  local mounts_file="$wou_workspace/proc-mounts-empty"

  printf 'tmpfs /tmp tmpfs rw,nosuid,nodev 0 0\n' >"$mounts_file" ||
    fail_case "$case_name" 'could not write the empty synthetic /proc/mounts fixture'

  printf '%s' "$mounts_file"
}

run_discovery_mode() {
  local stub
  local mounts_valid
  local mounts_empty
  local mounts_zero_byte
  local launch_capture
  local envelope
  local status
  local reason
  local captured

  wou_new_workspace discovery
  stub=$(wou_write_stub discovery)

  # (a) A drvfs mount with a real non-zero-byte 5.1 anchor -- proceeds normally, and the
  # captured -WorkingDirectory matches that mount's own drive letter (C, per the shared fixture).
  mounts_valid=$(wou_write_mounts_fixture discovery-valid)
  launch_capture="$wou_workspace/launch-capture-valid"
  : >"$launch_capture"

  status=0
  envelope=$(
    WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
    WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_valid" \
    WOU_STUB_LAUNCH_CAPTURE="$launch_capture" \
      "$WIN_OPEN_URL" 'https://example.com'
  ) || status=$?
  if (( status != 0 )); then
    printf 'Envelope: %s\n' "$envelope" >&2
    fail_case discovery "a valid non-zero-byte PowerShell 5.1 anchor did not proceed normally (exit $status)"
  fi
  require_envelope discovery "$envelope"
  [[ -s "$launch_capture" ]] ||
    fail_case discovery 'a valid fixture never reached the launch round trip'
  captured=$(<"$launch_capture")
  if [[ "$captured" != *"-WorkingDirectory 'C:\\'"* ]]; then
    printf 'Captured launch payload: %s\n' "$captured" >&2
    fail_case discovery "the discovered working directory did not match the fixture mount's drive letter (C)"
  fi

  # (b) Zero drvfs/9p/virtiofs lines at all -- exit 69, missing_prerequisite.
  mounts_empty=$(wou_write_empty_mounts_fixture discovery-empty)
  status=0
  envelope=$(
    WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
    WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_empty" \
      "$WIN_OPEN_URL" 'https://example.com'
  ) || status=$?
  if (( status != 69 )); then
    printf 'Envelope: %s\n' "$envelope" >&2
    fail_case discovery "zero drvfs/9p/virtiofs lines exited $status, expected 69"
  fi
  require_envelope discovery "$envelope"
  reason=$(/usr/bin/jq -r '.reason' <<<"$envelope")
  [[ "$reason" == 'missing_prerequisite' ]] ||
    fail_case discovery "zero-mount fixture reason was '$reason', expected 'missing_prerequisite'"

  # (c) Candidate PowerShell files all exist but are 0 bytes -- treated identically to absent,
  # never falsely accepted.
  mounts_zero_byte=$(wou_write_mounts_fixture discovery-zero-byte 0)
  status=0
  envelope=$(
    WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
    WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_zero_byte" \
      "$WIN_OPEN_URL" 'https://example.com'
  ) || status=$?
  if (( status != 69 )); then
    printf 'Envelope: %s\n' "$envelope" >&2
    fail_case discovery "a zero-byte PowerShell 5.1 anchor exited $status, expected 69 (must never be falsely accepted)"
  fi
  require_envelope discovery "$envelope"
  reason=$(/usr/bin/jq -r '.reason' <<<"$envelope")
  [[ "$reason" == 'missing_prerequisite' ]] ||
    fail_case discovery "zero-byte anchor fixture reason was '$reason', expected 'missing_prerequisite'"

  printf 'PASS discovery\n'
}

# ---------------------------------------------------------------------------------------------
# --cwd-cmdlet: the -WorkingDirectory guarantee lives on Start-Process (the cmdlet),
# never as a flag passed through to bin/win-pwsh itself.
# ---------------------------------------------------------------------------------------------

run_cwd_cmdlet_mode() {
  local stub
  local mounts_file
  local launch_capture
  local argv_capture
  local envelope
  local status
  local captured
  local arg

  wou_new_workspace cwd-cmdlet
  stub=$(wou_write_stub cwd-cmdlet)
  mounts_file=$(wou_write_mounts_fixture cwd-cmdlet)
  launch_capture="$wou_workspace/launch-capture"
  argv_capture="$wou_workspace/argv-capture"
  : >"$launch_capture"
  : >"$argv_capture"

  status=0
  envelope=$(
    WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
    WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_file" \
    WOU_STUB_LAUNCH_CAPTURE="$launch_capture" \
    WOU_STUB_ARGV_CAPTURE="$argv_capture" \
      "$WIN_OPEN_URL" 'https://example.com'
  ) || status=$?
  if (( status != 0 )); then
    printf 'Envelope: %s\n' "$envelope" >&2
    fail_case cwd-cmdlet "a registered-scheme URL did not open cleanly (exit $status)"
  fi
  require_envelope cwd-cmdlet "$envelope"
  [[ -s "$launch_capture" ]] ||
    fail_case cwd-cmdlet 'the launch round trip never invoked the capture stub'

  captured=$(<"$launch_capture")
  if [[ "$captured" != *"-WorkingDirectory 'C:\\'"* ]]; then
    printf 'Captured launch payload: %s\n' "$captured" >&2
    fail_case cwd-cmdlet \
      "the composed script did not carry -WorkingDirectory 'C:\\' as a Start-Process argument"
  fi

  [[ -s "$argv_capture" ]] ||
    fail_case cwd-cmdlet 'the raw argv capture file was never written'

  while IFS= read -r arg; do
    if [[ "$arg" == '-WorkingDirectory' || "$arg" == '-wd' ]]; then
      printf 'Raw argv line: %s\n' "$arg" >&2
      fail_case cwd-cmdlet \
        "the raw argv handed to bin/win-pwsh contained a bare $arg token -- the cmdlet-level cwd guarantee must never be passed to bin/win-pwsh itself"
    fi
  done <"$argv_capture"

  printf 'PASS cwd-cmdlet\n'
}

# ---------------------------------------------------------------------------------------------
# --help-contract: formalizes the --help acceptance criteria as committed
# assertions.
# ---------------------------------------------------------------------------------------------

run_help_contract_mode() {
  local help_out
  local help_status
  local help_out2
  local help_status2
  local piped_out
  local no_color_out
  local code
  local h_out
  local h_status
  local helpme_out
  local helpme_status
  local override_out
  local override_status

  help_out=$("$WIN_OPEN_URL" --help)
  help_status=$?
  help_out2=$("$WIN_OPEN_URL" --help extra garbage)
  help_status2=$?

  if (( help_status != 0 || help_status2 != 0 )); then
    fail_case help-contract \
      "--help exited $help_status and --help with trailing garbage exited $help_status2, both must be 0"
  fi
  if [[ "$help_out" != "$help_out2" ]]; then
    fail_case help-contract '--help and --help with trailing garbage did not produce byte-identical stdout'
  fi

  piped_out=$("$WIN_OPEN_URL" --help | /usr/bin/cat)
  no_color_out=$(NO_COLOR=1 "$WIN_OPEN_URL" --help)
  if [[ "$piped_out" != "$no_color_out" ]]; then
    fail_case help-contract '--help | cat was not byte-identical to NO_COLOR=1 --help'
  fi

  if [[ "$help_out" != *'NAME'* ]]; then
    fail_case help-contract '--help output is missing a NAME section'
  fi
  if [[ "$help_out" != *'usage:'* ]]; then
    fail_case help-contract '--help output is missing a usage line'
  fi
  for code in 64 69 74; do
    if [[ "$help_out" != *"$code"* ]]; then
      fail_case help-contract "--help output is missing the literal exit code $code"
    fi
  done

  h_out=$("$WIN_OPEN_URL" --h 2>&1)
  h_status=$?
  helpme_out=$("$WIN_OPEN_URL" --help-me 2>&1)
  helpme_status=$?

  if [[ "$h_out" == "$help_out" && "$h_status" == "$help_status" ]]; then
    fail_case help-contract '--h was wrongly treated as an exact match for --help'
  fi
  if [[ "$helpme_out" == "$help_out" && "$helpme_status" == "$help_status" ]]; then
    fail_case help-contract '--help-me was wrongly treated as an exact match for --help'
  fi

  override_out=$(WIN_OPEN_URL_PWSH_OVERRIDE=/nonexistent/does-not-exist "$WIN_OPEN_URL" --help)
  override_status=$?
  if (( override_status != 0 )); then
    fail_case help-contract \
      "--help with a nonexistent WIN_OPEN_URL_PWSH_OVERRIDE exited $override_status, expected 0 -- --help must never touch win_pwsh"
  fi
  if [[ "$override_out" != "$help_out" ]]; then
    fail_case help-contract '--help output changed when WIN_OPEN_URL_PWSH_OVERRIDE pointed at a nonexistent path'
  fi

  printf 'PASS help-contract\n'
}

# ---------------------------------------------------------------------------------------------
# --delivery: argv-delivery proof. A canary query string containing both & and %25
# survives byte-exact through the whole real code path, fully hermetically.
# ---------------------------------------------------------------------------------------------

run_delivery_mode() {
  local stub
  local mounts_file
  local launch_capture
  local envelope
  local status
  local captured
  local target_url='https://example.com/?a=1&b=2&c=100%25'

  wou_new_workspace delivery
  stub=$(wou_write_stub delivery)
  mounts_file=$(wou_write_mounts_fixture delivery)
  launch_capture="$wou_workspace/launch-capture"
  : >"$launch_capture"

  status=0
  envelope=$(
    WIN_OPEN_URL_PWSH_OVERRIDE="$stub" \
    WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$mounts_file" \
    WOU_STUB_LAUNCH_CAPTURE="$launch_capture" \
      "$WIN_OPEN_URL" "$target_url"
  ) || status=$?

  if (( status != 0 )); then
    printf 'Envelope: %s\n' "$envelope" >&2
    fail_case delivery "the canary URL did not open cleanly (exit $status)"
  fi
  require_envelope delivery "$envelope"

  [[ -s "$launch_capture" ]] ||
    fail_case delivery \
      'the launch capture file was never written -- the override seam did not take effect, so a real Windows call may have occurred'

  captured=$(<"$launch_capture")
  if ! /usr/bin/grep -qF -- "$target_url" <<<"$captured"; then
    printf 'Captured launch payload: %s\n' "$captured" >&2
    fail_case delivery 'the canary URL did not survive byte-exact in the captured launch payload'
  fi

  printf 'PASS delivery\n'
}

# ---------------------------------------------------------------------------------------------
# --failure-reasons: each failure envelope carries its documented reason and exit code.
# ---------------------------------------------------------------------------------------------

# expect_failure case_name want_status want_reason url [ENV=VALUE...]
expect_failure() {
  local case_name=$1 want_status=$2 want_reason=$3 url=$4
  shift 4
  local envelope status=0
  : >"$wou_workspace/launch-capture"
  envelope=$(/usr/bin/env \
    WIN_OPEN_URL_PWSH_OVERRIDE="$failure_stub" \
    WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$failure_mounts" \
    WOU_STUB_LAUNCH_CAPTURE="$wou_workspace/launch-capture" \
    "$@" "$WIN_OPEN_URL" "$url") || status=$?
  require_envelope "$case_name" "$envelope"
  /usr/bin/jq -e --arg r "$want_reason" '.opened == false and .reason == $r' <<<"$envelope" >/dev/null ||
    fail_case failure-reasons "$case_name: expected reason $want_reason, got ${envelope:0:200}"
  (( status == want_status )) ||
    fail_case failure-reasons "$case_name: exited $status, expected $want_status"
}

run_failure_reasons_mode() {
  local garbage_stub out denied='UtilBindVsockAnyPort: socket failed 1'

  wou_new_workspace failure-reasons
  failure_stub=$(wou_write_stub failure-reasons)
  failure_mounts=$(wou_write_mounts_fixture failure-reasons)
  garbage_stub="$wou_workspace/garbage-stub"
  printf '#!/usr/bin/env bash\necho not-an-envelope\n' >"$garbage_stub"
  chmod +x "$garbage_stub"

  expect_failure sentinel-url 64 sentinel_token_collision 'https://example.com/__WOU_URL__'
  expect_failure sentinel-drive 64 sentinel_token_collision 'https://example.com/__WOU_DRIVE__'
  [[ ! -s "$wou_workspace/launch-capture" ]] ||
    fail_case failure-reasons 'a sentinel collision still reached the launch round trip'
  expect_failure denied-check 69 host_interop_denied 'https://example.com/' WOU_STUB_REGISTRY_STDERR="$denied"
  expect_failure denied-launch 69 host_interop_denied 'https://example.com/' WOU_STUB_LAUNCH_STDERR="$denied"
  expect_failure garbage 74 wrapper_envelope_invalid 'https://example.com/' WIN_OPEN_URL_PWSH_OVERRIDE="$garbage_stub"
  expect_failure failed-launch 74 launch_failed 'https://example.com/' WOU_STUB_LAUNCH_EXIT=1
  # A non-integer exit_code is not a success.
  expect_failure fraction-exit 74 launch_failed 'https://example.com/' WOU_STUB_LAUNCH_EXIT=0.5

  # A wrapper that itself fails is reported with its real exit status, on either round trip.
  local exit_stub="$wou_workspace/exit-stub" trip
  printf '#!/usr/bin/env bash\ncase "$*" in *"$FAIL_ON"*) exit 7 ;; *) exec "%s" "$@" ;; esac\n' \
    "$failure_stub" >"$exit_stub"
  chmod +x "$exit_stub"
  for trip in 'Test-Path|scheme check' 'Start-Process|launch'; do
    out=$(/usr/bin/env FAIL_ON="${trip%%|*}" WIN_OPEN_URL_PWSH_OVERRIDE="$exit_stub" \
      WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$failure_mounts" "$WIN_OPEN_URL" 'https://example.com/') || :
    /usr/bin/jq -e --arg d "(${trip#*|}) exit=7" '.reason == "wrapper_envelope_invalid" and (.detail | endswith($d))' \
      <<<"$out" >/dev/null || fail_case failure-reasons "failed wrapper, ${trip#*|}: got ${out:0:300}"
  done

  # A malformed wrapper reply names the round trip it came from.
  local garbage_launch="$wou_workspace/garbage-launch-stub" detail
  printf '#!/usr/bin/env bash\ncase "$*" in *Start-Process*) echo not-an-envelope ;; *) exec "%s" "$@" ;; esac\n' \
    "$failure_stub" >"$garbage_launch"
  chmod +x "$garbage_launch"
  local stub want
  for stub in "$garbage_stub|scheme check" "$garbage_launch|launch"; do
    want=${stub#*|}
    detail=$(/usr/bin/env WIN_OPEN_URL_PWSH_OVERRIDE="${stub%%|*}" WIN_OPEN_URL_PROC_MOUNTS_OVERRIDE="$failure_mounts" \
      WOU_STUB_LAUNCH_CAPTURE="$wou_workspace/launch-capture" "$WIN_OPEN_URL" 'https://example.com/' | /usr/bin/jq -r .detail)
    [[ $detail == *"($want)"* ]] || fail_case failure-reasons "malformed reply detail does not name ($want): $detail"
  done

  expect_failure no-browser 69 no_default_browser 'https://example.com/' WOU_STUB_REGISTRY_STDOUT=False
  [[ ! -s "$wou_workspace/launch-capture" ]] ||
    fail_case failure-reasons 'no_default_browser still reached the launch round trip'
  local long_url argv_capture="$wou_workspace/argv-long"
  printf -v long_url 'https://example.com/?q=%032100d' 0
  : >"$argv_capture"
  expect_failure too-long 64 url_too_long "$long_url" WOU_STUB_ARGV_CAPTURE="$argv_capture"
  [[ ! -s "$argv_capture" ]] || fail_case failure-reasons 'url_too_long was rejected only after invoking PowerShell'

  printf 'PASS failure-reasons\n'
}

case "$run_mode" in
  delivery) run_delivery_mode ;;
  escaping) run_escaping_mode ;;
  scheme-gate) run_scheme_gate_mode ;;
  discovery) run_discovery_mode ;;
  cwd-cmdlet) run_cwd_cmdlet_mode ;;
  help-contract) run_help_contract_mode ;;
  failure-reasons) run_failure_reasons_mode ;;
  quote-breakout) run_quote_breakout_mode ;;
  all)
    run_delivery_mode
    run_escaping_mode
    run_scheme_gate_mode
    run_discovery_mode
    run_cwd_cmdlet_mode
    run_help_contract_mode
    run_failure_reasons_mode
    run_quote_breakout_mode
    ;;
esac
