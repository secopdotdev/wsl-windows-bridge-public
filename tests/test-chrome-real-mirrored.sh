#!/usr/bin/env bash
# With Chrome closed and a stale DevToolsActivePort, a mirrored host must report chrome_not_serving, never advise the
# elevated portproxy script (NAT only). Read-only; needs WSL interop.
set -u
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
[[ $(/usr/bin/wslinfo --networking-mode) == mirrored ]] || { echo "SKIP not mirrored"; exit 77; }
apf=$(mktemp); trap 'rm -f "$apf" "$apf.err"' EXIT
printf '1\n/devtools/browser/stale\n' >"$apf"
out=$(WIN_CHROME_REAL_APF=$apf "$repo/bin/win-chrome-real" --no-launch 2>"$apf.err")
reason=$(jq -r .reason <<<"$out")
if [[ $reason == chrome_not_serving ]] && ! grep -q portproxy-real.ps1 "$apf.err" && ! grep -q setup-windows "$apf.err"; then
  echo "PASS stale port file reports chrome_not_serving"
else
  echo "FAIL reason=$reason advice=$(cat "$apf.err")"; exit 1
fi
