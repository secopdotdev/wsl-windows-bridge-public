#!/usr/bin/env bash
# Every bin/ primitive listed here answers --help/-h with usage on stdout, exit 0, and no side
# effect. (The chrome and MCP wrappers are covered by their own suites.)
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo="$here/.."
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fails=0

for name in win-pwsh win-query win-kill win-launch win-open-url resolve-windows-host \
  check-windows-network-state install-browser-real-agent onboard-browser win-open-trigger-server
do
  for flag in --help -h; do
    mkdir -p "$tmp/cwd-$name$flag"
    # An empty WSL_INTEROP means a tool that fell through to Windows would fail, not act.
    out=$(cd "$tmp/cwd-$name$flag" && WSL_INTEROP='' timeout 30 "$repo/bin/$name" "$flag" 2>/dev/null </dev/null)
    rc=$?
    if [[ $rc -eq 0 && "${out,,}" == *usage* && -z "$(ls -A "$tmp/cwd-$name$flag")" ]]; then
      echo "PASS $name $flag"
    else
      echo "FAIL $name $flag (rc=$rc, stdout: ${out:0:80})"
      fails=$((fails+1))
    fi
  done
done

# A caller that branches on the exit status must be able to read the codes from --help.
# The Chrome tools come from a glob, so a new one is checked too.
chrome=$(cd "$repo/bin" && echo win-chrome-* *-mcp-windows)
for name in win-pwsh win-query win-kill win-launch win-open-url resolve-windows-host \
  check-windows-network-state $chrome
do
  out=$(WSL_INTEROP='' timeout 30 "$repo/bin/$name" --help 2>/dev/null </dev/null)
  if [[ ${out,,} == *$'\nexit: 0 '* || ${out,,} == *$'\nexit codes:'* ]]; then
    echo "PASS $name lists exit codes"
  else
    echo "FAIL $name lists exit codes"; fails=$((fails+1))
  fi
done

# A flag without its value is a usage error, never a hang. The empty npx path stops a wrapper that gets further.
for flag in --mode --hold; do
  WSL_INTEROP='' WIN_MCP_NPX=/nonexistent timeout 10 "$repo/bin/playwright-mcp-windows" "$flag" >/dev/null 2>&1 </dev/null
  rc=$?
  if [[ $rc -eq 64 ]]; then echo "PASS playwright-mcp-windows $flag without a value exits 64"
  else echo "FAIL playwright-mcp-windows $flag without a value exits 64 (rc=$rc)"; fails=$((fails+1)); fi
done

# One Node requirement: the one package.json declares is the one the README states (the MCP server and the window watcher set it).
need=$(jq -r '.engines.node // ""' "$repo/package.json"); need=${need#>=}
if [[ $need == 22.12 && $(jq -r '.packages[""].engines.node // ""' "$repo/package-lock.json") == ">=$need" ]] &&
   grep -qF "Node.js $need or later" "$repo/README.md" && grep -qF "Node.js $need+" "$repo/README.md" &&
   ! grep -qE 'Node\.js (1[0-9]|2[01])\b' "$repo/README.md"
then echo "PASS the README states the Node requirement package.json declares"
else echo "FAIL the README states the Node requirement package.json declares (package.json: ${need:-none})"; fails=$((fails+1)); fi

echo "fails=$fails"
exit $((fails > 0))
