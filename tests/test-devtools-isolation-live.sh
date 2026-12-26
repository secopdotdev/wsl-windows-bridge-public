#!/usr/bin/env bash
# Live proof of `chrome-devtools-mcp-windows --isolated` on a THROWAWAY Windows Chrome that this test starts itself.
# It never touches the shared automation Chrome: the wrapper runs as a sandbox copy whose win-chrome-ensure and
# win-chrome-kill are stand-ins pointing at the throwaway one. Needs WSL_INTEROP, mirrored networking, `npm ci` and the
# pinned chrome-devtools-mcp (npx). Exit 77: no Windows to run on.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo=$(cd -- "$here/.." && pwd -P)
[[ -S ${WSL_INTEROP-} && -x "/mnt/c/Program Files/Google/Chrome/Application/chrome.exe" ]] || { echo "SKIP: no WSL interop or no Windows Chrome"; exit 77; }
"$repo/bin/resolve-windows-host" | grep -q '"networking_mode":"mirrored"' || { echo "SKIP: needs mirrored networking"; exit 77; }

name=gg-signin-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
[[ $name =~ ^gg-signin-[0-9a-f]{16}$ ]] || { echo "FAIL: no profile name"; exit 1; }
profile=/mnt/c/tmp/$name
[[ ! -e $profile ]] || { echo "FAIL: $profile already exists"; exit 1; }
mkdir -p "$repo/.scratch"; work=$(mktemp -d "$repo/.scratch/devtools-live.XXXXXX") || exit 1

# Only processes whose command line names OUR profile folder; prints how many are left.
kill_ours() {
  "$repo/bin/win-pwsh" -Command "\$ours = { @(Get-CimInstance Win32_Process -Filter \"Name='chrome.exe'\" | Where-Object { \$_.CommandLine -like '*$name*' }) }; foreach (\$p in & \$ours) { Stop-Process -Id \$p.ProcessId -Force -ErrorAction SilentlyContinue }; Start-Sleep -Seconds 1; (& \$ours).Count"
}
cleanup() {
  trap '' INT TERM
  echo "cleanup: chrome processes left for $name: $(kill_ours | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["stdout"].strip())')"
  for _ in {1..20}; do rm -rf -- "$profile" 2>/dev/null; [[ -e $profile ]] || break; sleep 0.5; done
  [[ ! -e $profile ]] || echo "cleanup: could not delete $profile"
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"$repo/bin/win-chrome-signin" --profile-dir "C:\\tmp\\$name" || exit 1
for _ in {1..60}; do [[ -s $profile/DevToolsActivePort ]] && break; sleep 0.5; done
{ read -r port; read -r browser_path || true; } < <(tr -d '\r' <"$profile/DevToolsActivePort")
[[ ${port-} =~ ^[0-9]+$ && $port != 19222 && ${browser_path-} == /devtools/browser/* ]] || { echo "FAIL: no debugging port from the throwaway Chrome"; exit 1; }
echo "throwaway Chrome: $name on port $port"

# The real wrapper and the real proxy; only the two Chrome lifecycle tools are stand-ins.
mkdir -p "$work/r/bin" "$work/owners" "$work/tmp"
cp "$repo/bin/chrome-devtools-mcp-windows" "$work/r/bin/"
ln -s "$repo/tools" "$work/r/tools"
printf '#!/usr/bin/env bash\nprintf "{\\"ready\\":true,\\"cdp_url\\":\\"http://localhost:%s\\"}\\n"\n' "$port" >"$work/r/bin/win-chrome-ensure"
printf '#!/usr/bin/env bash\ntrue\n' >"$work/r/bin/win-chrome-kill"
chmod +x "$work/r/bin"/*

env -u CHROME_MODE TMPDIR="$work/tmp" WIN_CHROME_OWNERS_DIR_OVERRIDE="$work/owners" \
  LIVE_CDP="http://localhost:$port" LIVE_BROWSER_PATH="$browser_path" LIVE_WRAPPER="$work/r/bin/chrome-devtools-mcp-windows" \
  LIVE_PROXY="$repo/tools/cdp-context-proxy.mjs" \
  timeout 150 node --test --test-concurrency=1 --test-timeout=140000 "$here/devtools-isolation-live.test.mjs"
