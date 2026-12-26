#!/usr/bin/env bash
# Offline tests for the PowerShell setup, repair and removal commands, run with a Linux `pwsh`. Every Windows command they call is a
# stand-in, so nothing on any machine is read or changed. Without pwsh it prints SKIP.
#   REPO_UNDER_TEST=<tree>  checks another copy of scripts/ and docs/ (negative control).
set -u
unset WSL_INTEROP
[[ ${1-} == --help || ${1-} == -h ]] && { printf 'Usage: tests/test-windows-scripts.sh\nexit: 0 passed or skipped, 1 a check failed\n'; exit 0; }
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo=${REPO_UNDER_TEST:-$here/..}
pwsh_bin=$(command -v pwsh) || { echo 'SKIP: pwsh is not installed, the PowerShell scripts are not tested'; exit 0; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp ProgramData=$tmp WSB_REPO=$repo POWERSHELL_TELEMETRY_OPTOUT=1 POWERSHELL_UPDATECHECK=Off
fails=0

q() { printf "'%s'" "${1//\'/\'\'}"; }   # a PowerShell single-quoted string
results() {   # $1 name, $2 minimum PASS lines (a run that dies half way must not look like a pass), rest = pwsh arguments
  local name=$1 min=$2 line n=0 out; shift 2
  out=$(timeout 90 "$pwsh_bin" -NoProfile -NonInteractive "$@" </dev/null 2>&1)
  while IFS= read -r line; do
    case $line in PASS*) echo "$line"; n=$((n+1)) ;; FAIL*) echo "$line"; fails=$((fails+1)) ;; esac
  done <<<"$out"
  (( n >= min )) || { echo "FAIL $name: only $n PASS lines, expected at least $min"; printf '%s\n' "$out" | tail -n 15; fails=$((fails+1)); }
}

heal=$repo/scripts/heal-windows-chrome-cdp-portproxy.ps1
results 'setup, repair and removal' 18 -File "$here/test-setup-scripts.ps1"
results 'repair logic' 30 -Command ". $(q "$heal") -NoRun; \$global:HealMode='mock'; . $(q "$here/test-heal-script.ps1")"
results 'repair static' 7 -Command "\$global:StaticFile=$(q "$heal"); \$global:StaticKind='heal'; . $(q "$here/test-heal-static.ps1")"
results 'installer static' 3 -Command "\$global:StaticFile=$(q "$repo/scripts/install-windows-cdp-heal-task.ps1"); \$global:StaticKind='install'; . $(q "$here/test-heal-static.ps1")"

(( fails == 0 )) && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
