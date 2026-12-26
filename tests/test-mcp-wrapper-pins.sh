#!/usr/bin/env bash
# Static check (no network, no Chrome): the MCP wrappers pin their npx package versions.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fails=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }

# pins_ok <file> <VAR>: no @latest, VAR default is x.y.z, bash -n clean
pins_ok() {
  local f=$1 var=$2
  ! grep -q '@latest' "$f" \
    && grep -qE "^${var}=\"\\$\\{${var}:-[0-9]+\\.[0-9]+\\.[0-9]+\\}\"" "$f" \
    && bash -n "$f"
}

check "playwright wrapper pinned" 'pins_ok "$here/../bin/playwright-mcp-windows" PW_MCP_VERSION'
check "devtools wrapper pinned"   'pins_ok "$here/../bin/chrome-devtools-mcp-windows" CDP_MCP_VERSION'
check "no test, tool or script downloads an unpinned MCP package" '! grep -rn "mcp@latest" --exclude="$(basename "${BASH_SOURCE[0]}")" "$here" "$here/../tools" "$here/../scripts" "$here/../bin"'

# negative control: injected @latest must make the check fail
cp "$here/../bin/playwright-mcp-windows" "$tmp/bad"
echo 'npx @playwright/mcp@latest' >> "$tmp/bad"
check "negative control: @latest detected" '! pins_ok "$tmp/bad" PW_MCP_VERSION'
# negative control 2: missing pin variable must fail
check "negative control: wrong var detected" '! pins_ok "$here/../bin/playwright-mcp-windows" NOPE_VERSION'

# --- npx is resolved explicitly (no network, no Chrome: the wrappers run in a sandbox with stand-in ensure/kill/npx) -----------
mkdir -p "$tmp/r/bin" "$tmp/tools" "$tmp/node"
for t in bash dirname readlink python3 sleep cat; do ln -s "$(command -v "$t")" "$tmp/tools/$t"; done
for w in playwright-mcp-windows chrome-devtools-mcp-windows; do cp "$here/../bin/$w" "$tmp/r/bin/$w"; done
printf '#!/usr/bin/env bash\necho ensure >>"%s"\nprintf "{\\"ready\\":true,\\"cdp_url\\":\\"http://127.0.0.1:1\\"}\\n"\n' "$tmp/calls" >"$tmp/r/bin/win-chrome-ensure"
printf '#!/usr/bin/env bash\ntrue\n' >"$tmp/r/bin/win-chrome-kill"
printf '#!/usr/bin/env bash\necho "npx $0 ${PATH%%%%:*}" >>"%s"\necho "args $*" >>"%s"\n' "$tmp/calls" "$tmp/calls" >"$tmp/node/npx"
chmod +x "$tmp/r/bin"/win-chrome-* "$tmp/node/npx"
# run <wrapper> <PATH> [VAR=value...]
run() { : >"$tmp/calls"; local w=$1 p=$2; shift 2; out=$(env -i PATH="$p" "$@" "$tmp/tools/bash" "$tmp/r/bin/$w" </dev/null 2>&1); rc=$?; }
for w in playwright-mcp-windows chrome-devtools-mcp-windows; do
  run "$w" "$tmp/tools"
  check "$w: no npx -> npx_not_found, exit 69, Chrome not touched" '[[ $rc -eq 69 && $out == *npx_not_found* && ! -s $tmp/calls ]]'
  for win in '/mnt/c/Program Files/nodejs/npx' '/opt/x/npx.cmd' '/opt/x/npx.exe'; do
    run "$w" "$tmp/node:$tmp/tools" WIN_MCP_NPX="$win"
    check "$w: Windows npx ($win) -> npx_is_windows, exit 69, Chrome not touched" '[[ $rc -eq 69 && $out == *npx_is_windows* && ! -s $tmp/calls ]]'
  done
  run "$w" "$tmp/tools" WIN_MCP_NPX="$tmp/node/npx"
  check "$w: named npx is run by absolute path with its own dir first on PATH" '[[ $rc -eq 0 ]] && grep -qx "npx $tmp/node/npx $tmp/node" "$tmp/calls"'
  run "$w" "$tmp/tools:$tmp/node"
  check "$w: npx found on PATH is run by absolute path" '[[ $rc -eq 0 ]] && grep -qx "npx $tmp/node/npx $tmp/node" "$tmp/calls"'
done
run chrome-devtools-mcp-windows "$tmp/tools:$tmp/node"
check "devtools server is started with Google usage statistics and CrUX lookups off" 'grep -qE "^args .* --no-usage-statistics( |$)" "$tmp/calls" && grep -qE "^args .* --no-performance-crux( |$)" "$tmp/calls"'

# --- --isolated (devtools only): the server goes through the filtering proxy, or does not start at all ----------------------
w=chrome-devtools-mcp-windows
token=$(printf 'ab%.0s' {1..24})
printf '#!/usr/bin/env bash\necho ensure >>"%s"\n: >"%s/$2"\nprintf "{\\"ready\\":true,\\"cdp_url\\":\\"http://localhost:1\\"}\\n"\n' "$tmp/calls" "$tmp/owners" >"$tmp/r/bin/win-chrome-ensure"
printf '#!/usr/bin/env bash\necho release >>"%s"\n' "$tmp/calls" >"$tmp/r/bin/win-chrome-kill"
# stand-in for `node tools/cdp-context-proxy.mjs`: STUB_PROXY picks how it behaves
cat >"$tmp/node/node" <<STUB
#!/usr/bin/env bash
echo "proxy \$*" >>"$tmp/calls"
echo \$\$ >"$tmp/proxy.pid"
case \${STUB_PROXY:-ok} in
  die) echo boom >&2; exit 1 ;;
  garbage) echo Listening ;;
  silent) ;;
  *) echo "ws://localhost:2/$token" ;;
esac
exec sleep 40 2>/dev/null   # not holding the captured stderr, so a leaked proxy is seen as alive
STUB
chmod +x "$tmp/node/node"
mkdir -p "$tmp/owners" "$tmp/nonode"; cp "$tmp/node/npx" "$tmp/nonode/npx"
# iso [VAR=value...] -- [wrapper args...]
iso() {
  local env=()
  while [[ $1 != -- ]]; do env+=("$1"); shift; done; shift
  : >"$tmp/calls"; rm -f "$tmp/proxy.pid"
  out=$(env -i PATH="$tmp/tools" WIN_MCP_NPX="$tmp/node/npx" WIN_CHROME_OWNERS_DIR_OVERRIDE="$tmp/owners" ${env[@]+"${env[@]}"} \
    "$tmp/tools/bash" "$tmp/r/bin/$w" "$@" </dev/null 2>&1); rc=$?
}
proxy_gone() { [[ -s $tmp/proxy.pid ]] && ! kill -0 "$(<"$tmp/proxy.pid")" 2>/dev/null; }
count() { grep -c "^$1" "$tmp/calls"; }

iso --
check "no flag: server attaches to Chrome directly, no proxy" '[[ $rc -eq 0 && $(count proxy) -eq 0 ]] && grep -qE "^args .* --browserUrl http://localhost:1( |$)" "$tmp/calls" && ! grep -q wsEndpoint "$tmp/calls"'
iso -- --isolated
check "--isolated: proxy started for this Chrome, owned by the wrapper" 'grep -qE "^proxy $tmp/r/tools/cdp-context-proxy\.mjs http://localhost:1 --owner-pid [0-9]+$" "$tmp/calls"'
check "--isolated: server gets the proxy endpoint and never the direct one" '[[ $rc -eq 0 ]] && grep -qE "^args .* --wsEndpoint ws://localhost:2/$token( |$)" "$tmp/calls" && ! grep -q browserUrl "$tmp/calls"'
check "--isolated: proxy stopped and Chrome released when the server ends" 'proxy_gone && [[ $(count release) -eq 1 ]]'
for how in die garbage silent; do
  iso STUB_PROXY=$how -- --isolated
  check "--isolated, proxy $how: exit 69, no server, proxy gone, Chrome released" '[[ $rc -eq 69 && $out == *devtools_proxy_failed* && $(count npx) -eq 0 && $(count release) -eq 1 ]] && proxy_gone'
done
iso WIN_MCP_NPX="$tmp/nonode/npx" -- --isolated
check "--isolated without node: exit 69, no server" '[[ $rc -eq 69 && $out == *devtools_proxy_failed* && $(count npx) -eq 0 ]]'
iso -- --mode real --isolated
check "--mode real --isolated: usage error, nothing called" '[[ $rc -eq 64 && ! -s $tmp/calls ]]'
iso -- --isolated --mode real
check "--isolated --mode real: usage error, nothing called" '[[ $rc -eq 64 && ! -s $tmp/calls ]]'
iso CHROME_MODE=real -- --isolated
check "CHROME_MODE=real --isolated: usage error, nothing called" '[[ $rc -eq 64 && ! -s $tmp/calls ]]'
iso -- --isolated=true
check "a misspelled --isolated= is refused, not ignored" '[[ $rc -eq 64 && ! -s $tmp/calls ]]'
iso -- --help
check "--help lists --isolated" '[[ $rc -eq 0 && $out == *--isolated* && $out == *$'\''\nexit: 0 '\''* && ! -s $tmp/calls ]]'

# TERM while the server runs: the proxy goes too
mkdir -p "$tmp/slow"; cp "$tmp/node/node" "$tmp/slow/node"
printf '#!/usr/bin/env bash\necho npx >>"%s"\nsleep 30\n' "$tmp/calls" >"$tmp/slow/npx"; chmod +x "$tmp/slow/npx"
: >"$tmp/calls"; rm -f "$tmp/proxy.pid"
env -i PATH="$tmp/tools" WIN_MCP_NPX="$tmp/slow/npx" WIN_CHROME_OWNERS_DIR_OVERRIDE="$tmp/owners" "$tmp/tools/bash" "$tmp/r/bin/$w" --isolated </dev/null >/dev/null 2>&1 &
wpid=$!
for _ in {1..50}; do grep -qx npx "$tmp/calls" && break; sleep 0.2; done
kill -TERM "$wpid"; wait "$wpid"; rc=$?
check "--isolated stopped by TERM: exit 143, proxy stopped, Chrome released" '[[ $rc -eq 143 && $(count release) -eq 1 ]] && proxy_gone'

[[ $fails -eq 0 ]] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
