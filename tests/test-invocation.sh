#!/usr/bin/env bash

set -u
set -o pipefail

usage() {
  printf 'Usage: tests/test-invocation.sh [--canary|--streams|--cwd|--cwd-red|--discovery|--unicode|--preamble]\n' >&2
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
  --canary) run_mode=canary ;;
  --streams) run_mode=streams ;;
  --cwd) run_mode=cwd ;;
  --cwd-red) run_mode=cwd-red ;;
  --discovery) run_mode=discovery ;;
  --unicode) run_mode=unicode ;;
  --preamble) run_mode=preamble ;;
  *)
    usage
    exit 64
    ;;
esac

if ! repo_root=$(cd -- "$(/usr/bin/dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P); then
  fail_case setup 'could not resolve repository root'
fi

readonly WIN_PWSH="$repo_root/bin/win-pwsh"
readonly HOSTNAME_EXE='/mnt/c/Windows/System32/hostname.exe'

for required_path in \
  "$WIN_PWSH" \
  "$HOSTNAME_EXE" \
  /usr/bin/mktemp \
  /usr/bin/sed \
  /usr/bin/jq \
  /usr/bin/iconv \
  /usr/bin/unlink \
  /usr/bin/rmdir
do
  [[ -x "$required_path" ]] ||
    fail_case setup "required executable is missing or unusable: $required_path"
done

require_envelope() {
  local case_name=$1
  local envelope=$2

  if ! /usr/bin/jq -e \
      'type == "object" and
       (keys | sort == ["exit_code","stderr","stdout"]) and
       (.stdout | type == "string") and
       (.stderr | type == "string") and
       (.exit_code | type == "number")' \
      <<<"$envelope" >/dev/null
  then
    printf 'Captured output: %s\n' "$envelope" >&2
    fail_case "$case_name" 'wrapper output is not the three-field JSON envelope'
  fi
}

direct_dir=
direct_stdout_file=
direct_stderr_file=

cleanup_direct_capture() {
  [[ -n "$direct_stdout_file" && ! -e "$direct_stdout_file" ]] ||
    [[ -z "$direct_stdout_file" ]] ||
    /usr/bin/unlink -- "$direct_stdout_file" ||
    :
  [[ -n "$direct_stderr_file" && ! -e "$direct_stderr_file" ]] ||
    [[ -z "$direct_stderr_file" ]] ||
    /usr/bin/unlink -- "$direct_stderr_file" ||
    :
  [[ -z "$direct_dir" ]] || /usr/bin/rmdir -- "$direct_dir" 2>/dev/null || :
}

run_canary() {
  local direct_exit
  local direct_stdout
  local direct_stderr
  local canary_envelope

  if ! direct_dir=$(/usr/bin/mktemp -d /tmp/test-invocation.XXXXXX); then
    fail_case canary 'could not create private diagnostic directory'
  fi
  direct_stdout_file="$direct_dir/direct.stdout"
  direct_stderr_file="$direct_dir/direct.stderr"
  trap cleanup_direct_capture EXIT

  if "$HOSTNAME_EXE" >"$direct_stdout_file" 2>"$direct_stderr_file"; then
    direct_exit=0
  else
    direct_exit=$?
  fi

  if ! direct_stdout=$(/usr/bin/sed 's/\r$//' "$direct_stdout_file"); then
    fail_case canary 'could not normalize direct diagnostic stdout'
  fi
  if ! direct_stderr=$(/usr/bin/sed 's/\r$//' "$direct_stderr_file"); then
    fail_case canary 'could not normalize direct diagnostic stderr'
  fi

  case "$direct_exit" in
    0)
      if [[ -z "$direct_stdout" || -n "$direct_stderr" ]]; then
        printf 'Direct exit: %s\nDirect stdout: %s\nDirect stderr: %s\n' \
          "$direct_exit" "$direct_stdout" "$direct_stderr" >&2
        fail_case canary 'direct hostname success did not return clean, nonempty output'
      fi
      ;;
    126)
      if [[ -n "$direct_stdout" || "$direct_stderr" != *'Exec format error'* ]]; then
        printf 'Direct exit: %s\nDirect stdout: %s\nDirect stderr: %s\n' \
          "$direct_exit" "$direct_stdout" "$direct_stderr" >&2
        fail_case canary 'exit 126 did not reproduce the Exec format diagnostic'
      fi
      ;;
    *)
      printf 'Direct exit: %s\nDirect stdout: %s\nDirect stderr: %s\n' \
        "$direct_exit" "$direct_stdout" "$direct_stderr" >&2
      fail_case canary 'direct hostname diagnostic returned an unsupported state'
      ;;
  esac

  cleanup_direct_capture
  trap - EXIT
  direct_dir=
  direct_stdout_file=
  direct_stderr_file=

  if ! canary_envelope=$("$WIN_PWSH" -Command '[Environment]::MachineName'); then
    fail_case canary 'production wrapper failed before emitting an envelope'
  fi
  require_envelope canary "$canary_envelope"

  if /usr/bin/jq -e \
      '(.stderr | contains("UtilBindVsockAnyPort")) and
       (.stderr | contains("socket failed 1"))' \
      <<<"$canary_envelope" >/dev/null
  then
    /usr/bin/jq -r '.stderr' <<<"$canary_envelope" >&2
    fail_case canary \
      'WSL host interop was denied; rerun with approved host-interop permission'
  fi

  if ! /usr/bin/jq -e \
      '.exit_code == 0 and
       .stdout != "" and
       (.stdout | endswith("\n")) and
       (.stdout | contains("\r") | not) and
       .stderr == ""' \
      <<<"$canary_envelope" >/dev/null
  then
    printf 'Canary envelope: %s\n' "$canary_envelope" >&2
    fail_case canary 'the independent /init machine-name assertion failed'
  fi

  printf 'PASS canary\n'
}

run_streams() {
  local stream_envelope
  local stream_command

  stream_command='$utf8=[Text.UTF8Encoding]::new($false);
$OutputEncoding=[Console]::InputEncoding=[Console]::OutputEncoding=$utf8;
$PSStyle.OutputRendering="PlainText";
Write-Output "OUT:Grüße 世界 🧪";
Write-Error "ERR:Zażółć gęślą jaźń";
exit 37'

  if ! stream_envelope=$("$WIN_PWSH" -Command "$stream_command"); then
    fail_case streams 'production wrapper failed before emitting an envelope'
  fi
  require_envelope streams "$stream_envelope"

  if /usr/bin/jq -e \
      '(.stderr | contains("UtilBindVsockAnyPort")) and
       (.stderr | contains("socket failed 1"))' \
      <<<"$stream_envelope" >/dev/null
  then
    /usr/bin/jq -r '.stderr' <<<"$stream_envelope" >&2
    fail_case streams \
      'WSL host interop was denied; rerun with approved host-interop permission'
  fi

  if ! /usr/bin/jq -e \
      '.stdout == "OUT:Grüße 世界 🧪\n" and
       (.stderr | contains("ERR:Zażółć gęślą jaźń")) and
       .exit_code == 37 and
       (.stdout | contains("\r") | not) and
       (.stderr | contains("\r") | not)' \
      <<<"$stream_envelope" >/dev/null
  then
    printf 'Streams envelope: %s\n' "$stream_envelope" >&2
    fail_case streams 'Unicode, line-ending, or child-exit assertion failed'
  fi

  if ! /usr/bin/jq -j '.stdout' <<<"$stream_envelope" |
      /usr/bin/iconv -f UTF-8 -t UTF-8 >/dev/null
  then
    fail_case streams 'stdout is not valid UTF-8'
  fi
  if ! /usr/bin/jq -j '.stderr' <<<"$stream_envelope" |
      /usr/bin/iconv -f UTF-8 -t UTF-8 >/dev/null
  then
    fail_case streams 'stderr is not valid UTF-8'
  fi

  printf 'PASS streams\n'
}

# ---------------------------------------------------------------------------
# UNC-cwd regression: bin/win-pwsh must run PowerShell in a real Windows directory
# ---------------------------------------------------------------------------
#
#   --cwd      GREEN. Asserts the live bin/win-pwsh reports a real Windows filesystem working
#              directory (never a \\wsl UNC path), that it matches the wrapper's own configured
#              value, that the three-key envelope contract and exit_code authority are
#              unchanged, and that a caller-supplied -WorkingDirectory is rejected with exit 64.
#   --cwd-red  RED proof. Materializes the PRE-FIX source read-only from git's object store
#              (HEAD:bin/win-pwsh) into a temp dir and asserts the SPECIFIC pre-fix signature --
#              a \\wsl-prefixed UNC working directory -- never a bare nonzero exit. It reads the
#              object store only and runs no worktree-, index-, or stash-mutating git command:
#              snapshotting an already-clean file is a no-op that still exits 0, so a paired
#              restore would act on unrelated content.
#
# Neither mode performs a real ShellExecute of a URL. That would open a browser window on the
# operator's desktop, and it is unnecessary: the working directory is the proven proximate cause
# (prefixing Set-Location 'C:\' makes the identical failing command work), so asserting the
# working directory is the deterministic, non-destructive proxy. --cwd-red is deliberately left
# out of the combined run, since it legitimately SKIPs once the fix is at HEAD.

cwd_check_interop_denial() {
  local case_name=$1
  local envelope=$2

  if /usr/bin/jq -e \
      '(.stderr | contains("UtilBindVsockAnyPort")) and
       (.stderr | contains("socket failed 1"))' \
      <<<"$envelope" >/dev/null
  then
    /usr/bin/jq -r '.stderr' <<<"$envelope" >&2
    fail_case "$case_name" \
      'WSL host interop was denied; rerun with approved host-interop permission'
  fi
}

run_cwd() {
  local envelope
  local location_path
  local provider_name
  local exit_envelope
  local guard_stderr
  local guard_status

  # Tests 1-3: one call returns both the working directory and its PowerShell provider.
  # shellcheck disable=SC2016  # $l is a literal PowerShell variable, not a shell expansion
  if ! envelope=$("$WIN_PWSH" -Command \
      '$l = Get-Location; [Console]::Out.WriteLine($l.Path); [Console]::Out.WriteLine($l.Provider.Name); exit 0')
  then
    fail_case cwd 'production wrapper failed before emitting an envelope'
  fi
  require_envelope cwd "$envelope"
  cwd_check_interop_denial cwd "$envelope"

  if ! /usr/bin/jq -e '.exit_code == 0' <<<"$envelope" >/dev/null; then
    printf 'Cwd envelope: %s\n' "$envelope" >&2
    fail_case cwd 'the working-directory query itself failed'
  fi

  location_path=$(/usr/bin/jq -r '.stdout | split("\n")[0]' <<<"$envelope")
  provider_name=$(/usr/bin/jq -r '.stdout | split("\n")[1]' <<<"$envelope")

  # Test 1 -- never a \\wsl UNC path. This is the defect signature: PowerShell inheriting the
  # caller's WSL cwd, which made ShellExecute silently open nothing while still reporting
  # exit_code 0. The match is a CONTAINS,
  # not a prefix: PowerShell provider-qualifies a location it cannot express on the current
  # drive, so the UNC form arrives as
  # Microsoft.PowerShell.Core\FileSystem::\\wsl.localhost\... rather than starting with \\wsl.
  if [[ "$location_path" == *'\\wsl'* ]]; then
    printf 'Reported working directory: %s\n' "$location_path" >&2
    fail_case cwd 'PowerShell inherited a \\wsl UNC working directory'
  fi

  # Test 2 -- the root of the discovered system drive.
  if [[ ! "$location_path" =~ ^[A-Z]:\\$ ]]; then
    printf 'Reported: %s\n' "$location_path" >&2
    fail_case cwd 'the reported working directory is not a Windows drive root'
  fi

  # Test 3 -- a real Windows filesystem provider, not a virtual one.
  if [[ "$provider_name" != 'FileSystem' ]]; then
    printf 'Reported provider: %s\n' "$provider_name" >&2
    fail_case cwd 'the working directory is not backed by the FileSystem provider'
  fi

  # Test 4 -- the three-key envelope contract and exit_code authority are unchanged.
  if ! exit_envelope=$("$WIN_PWSH" -Command 'exit 41'); then
    fail_case cwd 'production wrapper failed before emitting an envelope for the exit-code check'
  fi
  require_envelope cwd "$exit_envelope"
  cwd_check_interop_denial cwd "$exit_envelope"
  if ! /usr/bin/jq -e '.exit_code == 41' <<<"$exit_envelope" >/dev/null; then
    printf 'Exit-code envelope: %s\n' "$exit_envelope" >&2
    fail_case cwd 'exit_code is no longer the authoritative Windows child result'
  fi

  # Test 5 -- a caller-supplied -WorkingDirectory is rejected, never silently last-one-wins.
  guard_status=0
  guard_stderr=$("$WIN_PWSH" -WorkingDirectory 'C:\Windows' -Command '(Get-Location).Path' \
    2>&1 >/dev/null) || guard_status=$?
  if (( guard_status != 64 )); then
    printf 'Guard exit: %s\nGuard stderr: %s\n' "$guard_status" "$guard_stderr" >&2
    fail_case cwd 'a caller-supplied -WorkingDirectory was not rejected with exit 64'
  fi

  printf 'PASS cwd (%s, FileSystem provider, envelope contract intact, caller -WorkingDirectory rejected)\n' \
    "$location_path"
}

cwd_red_dir=

cleanup_cwd_red_dir() {
  [[ -z "${cwd_red_dir:-}" ]] || /usr/bin/rm -rf -- "$cwd_red_dir" 2>/dev/null || :
  cwd_red_dir=
}

run_cwd_red() {
  local red_pwsh
  local envelope
  local location_path

  [[ -x /usr/bin/git ]] ||
    fail_case cwd-red 'required executable is missing or unusable: /usr/bin/git'

  trap cleanup_cwd_red_dir EXIT
  if ! cwd_red_dir=$(/usr/bin/mktemp -d /tmp/test-invocation-cwd-red.XXXXXX); then
    fail_case cwd-red 'could not create the pre-fix source directory'
  fi
  red_pwsh="$cwd_red_dir/win-pwsh"

  if ! (cd -- "$repo_root" && /usr/bin/git show HEAD:bin/win-pwsh) >"$red_pwsh"; then
    fail_case cwd-red 'could not materialize bin/win-pwsh from the git object store'
  fi
  chmod +x "$red_pwsh" || fail_case cwd-red 'could not mark the pre-fix source executable'

  # Once the fix is at HEAD there is no longer a defect to reproduce. SKIP cleanly rather than
  # rotting into a guaranteed failure. bin/win-pwsh depends only on absolute paths, so the temp
  # copy runs correctly with no override seam needed.
  if /usr/bin/grep -Fq 'WIN_CWD' "$red_pwsh"; then
    printf 'SKIP cwd-red (fix already at HEAD; RED evidence recorded in the SUMMARY)\n'
    return 0
  fi

  if ! envelope=$("$red_pwsh" -Command '(Get-Location).Path'); then
    fail_case cwd-red 'the pre-fix wrapper failed before emitting an envelope'
  fi
  require_envelope cwd-red "$envelope"
  cwd_check_interop_denial cwd-red "$envelope"

  location_path=$(/usr/bin/jq -r '.stdout' <<<"$envelope")
  location_path=${location_path%$'\n'}

  # CONTAINS, not prefix -- see the matching note in run_cwd's Test 1: PowerShell
  # provider-qualifies the UNC form as Microsoft.PowerShell.Core\FileSystem::\\wsl.localhost\...
  if [[ "$location_path" != *'\\wsl'* ]]; then
    printf 'Pre-fix reported working directory: %s\n' "$location_path" >&2
    fail_case cwd-red \
      'the pre-fix wrapper did not reproduce the UNC working-directory signature'
  fi

  printf 'RED-PROOF evidence: pre-fix (Get-Location).Path = %s\n' "$location_path"
  printf 'PASS cwd-red (UNC working-directory signature reproduced against HEAD:bin/win-pwsh)\n'
}

# --discovery (hermetic): the PowerShell host comes from /proc/mounts, never a fixed /mnt/c path.
# WIN_PWSH_INIT_OVERRIDE stands in for /init and records the argv it was handed.
discovery_dir=

cleanup_discovery_dir() {
  [[ -z "${discovery_dir:-}" ]] || /usr/bin/rm -rf -- "$discovery_dir" 2>/dev/null || :
  discovery_dir=
}

run_discovery() {
  local root ps51 ps7 stub mounts status

  trap cleanup_discovery_dir EXIT
  discovery_dir=$(/usr/bin/mktemp -d /tmp/test-invocation-discovery.XXXXXX) ||
    fail_case discovery 'could not create the fixture directory'
  root="$discovery_dir/drive-t"
  ps51="$root/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
  ps7="$root/Program Files/PowerShell/7/pwsh.exe"
  stub="$discovery_dir/init-stub"
  mounts="$discovery_dir/mounts"
  /usr/bin/mkdir -p -- "${ps51%/*}" "${ps7%/*}"
  printf 'x' >"$ps51"
  : >"$ps7"
  /usr/bin/chmod +x "$ps51" "$ps7"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' >"$stub"
  /usr/bin/chmod +x "$stub"
  printf 'none %s 9p rw,aname=drvfs;path=T:\\;x 0 0\n' "$root" >"$mounts"

  discovery_argv() {
    WIN_PWSH_PROC_MOUNTS_OVERRIDE="$mounts" WIN_PWSH_INIT_OVERRIDE="$stub" \
      "$WIN_PWSH" -Command 'exit 0' | /usr/bin/jq -r '.stdout'
  }

  # A 0-byte pwsh 7 (App-Execution-Alias shape) is skipped in favour of Windows PowerShell 5.1.
  [[ "$(discovery_argv | /usr/bin/sed -n 1p)" == "$ps51" ]] ||
    fail_case discovery 'did not fall back to the discovered Windows PowerShell 5.1'
  printf 'x' >"$ps7"
  [[ "$(discovery_argv | /usr/bin/sed -n 1p)" == "$ps7" ]] ||
    fail_case discovery 'did not prefer the discovered PowerShell 7'
  discovery_argv | /usr/bin/grep -Fxq 'T:\' ||
    fail_case discovery 'working directory did not use the discovered drive letter'

  printf 'tmpfs /tmp tmpfs rw 0 0\n' >"$mounts"
  status=0
  WIN_PWSH_PROC_MOUNTS_OVERRIDE="$mounts" WIN_PWSH_INIT_OVERRIDE="$stub" \
    "$WIN_PWSH" -Command 'exit 0' >/dev/null 2>&1 || status=$?
  (( status == 69 )) || fail_case discovery "no discoverable drive exited $status, expected 69"

  printf 'PASS discovery\n'
}

# --unicode: non-ASCII stdout survives the envelope without the caller setting any encoding.
run_unicode() {
  local envelope
  # shellcheck disable=SC2016  # PowerShell expression, not a shell expansion
  envelope=$("$WIN_PWSH" -Command '[string][char]0x00E9 + [char]0x4E2D + [char]::ConvertFromUtf32(0x1F9EA)') ||
    fail_case unicode 'production wrapper failed before emitting an envelope'
  require_envelope unicode "$envelope"
  if ! /usr/bin/jq -e '.exit_code == 0 and .stdout == "é中🧪\n"' <<<"$envelope" >/dev/null; then
    printf 'Unicode envelope: %s\n' "$envelope" >&2
    fail_case unicode 'non-ASCII stdout did not survive the envelope'
  fi
  printf 'PASS unicode\n'
}

# --preamble: the UTF-8 line goes in front of the -Command text only. A -File script's own -C or
# -Command parameter arrives unchanged (stub instead of /init), and a command that must start with
# `using` or `param` still does, whatever comments or attributes come first (real PowerShell).
run_preamble() {
  local stub argv body envelope
  local -a argv_case

  trap cleanup_discovery_dir EXIT
  discovery_dir=$(/usr/bin/mktemp -d /tmp/test-invocation-preamble.XXXXXX) ||
    fail_case preamble 'could not create the fixture directory'
  stub="$discovery_dir/init-stub"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' >"$stub"
  /usr/bin/chmod +x "$stub"

  for argv in '-File x.ps1 -C value' '-File x.ps1 -Command value' '-f x.ps1 -c value' \
    '-EncodedCommand QQA= -c value' 'x.ps1 -Command value'; do
    read -r -a argv_case <<<"$argv"
    envelope=$(WIN_PWSH_INIT_OVERRIDE="$stub" "$WIN_PWSH" "${argv_case[@]}")
    [[ "$(/usr/bin/jq -r '.stdout' <<<"$envelope")" != *OutputEncoding* ]] ||
      fail_case preamble "the UTF-8 line was put into a script's own parameter: $argv"
  done
  envelope=$(WIN_PWSH_INIT_OVERRIDE="$stub" "$WIN_PWSH" -ExecutionPolicy Bypass -Command 'exit 0')
  [[ "$(/usr/bin/jq -r '.stdout' <<<"$envelope")" == *OutputEncoding* ]] ||
    fail_case preamble 'a plain -Command lost the UTF-8 line'

  # A leading type expression is not an attribute, even with a param block later in the command.
  for body in '[int]$x = 1; & { param($a) $a } $x' $'[Console]::Out.Flush()\nfunction f { param($a) $a }' \
    'processes = 1'; do
    envelope=$(WIN_PWSH_INIT_OVERRIDE="$stub" "$WIN_PWSH" -Command "$body")
    [[ "$(/usr/bin/jq -r '.stdout' <<<"$envelope")" == *OutputEncoding* ]] ||
      fail_case preamble "$(printf '%q' "$body") lost the UTF-8 line"
  done

  for body in \
    $'# header\nusing namespace System.Text\n[StringBuilder]::new().Length' \
    $'#requires -Version 5\n\n<# doc\n#>\nusing namespace System.Text\n[StringBuilder]::new().Length' \
    $'# header\nparam($a = 0)\n$a' \
    '[CmdletBinding()] param($a = 0) $a' \
    $'<# doc #> [CmdletBinding()]\n# more\nparam($a = 0)\n$a' \
    '[CmdletBinding()][OutputType([int])] param($a = 0) $a' \
    $'# header\nbegin { $a = 0 }\nprocess { $a }' \
    'process{ 0 }' \
    'clean { } end { 0 }' \
    $'param <# c #> ($a = 0)\n$a' \
    $'param # c\n($a = 0)\n$a' \
    'begin <# c #> { } end { 0 }' \
    $'# header\rparam($a = 0)\r$a'; do
    envelope=$("$WIN_PWSH" -Command "$body" </dev/null)
    /usr/bin/jq -e '.exit_code == 0 and .stderr == "" and .stdout == "0\n"' <<<"$envelope" >/dev/null ||
      fail_case preamble "$(printf '%q' "$body") gave ${envelope:0:300}"
  done

  printf 'PASS preamble\n'
}

case "$run_mode" in
  preamble) run_preamble ;;
  discovery) run_discovery ;;
  unicode) run_unicode ;;
  canary) run_canary ;;
  streams) run_streams ;;
  cwd) run_cwd ;;
  cwd-red) run_cwd_red ;;
  all)
    run_canary
    run_streams
    run_cwd
    run_unicode
    run_discovery
    run_preamble
    ;;
esac
