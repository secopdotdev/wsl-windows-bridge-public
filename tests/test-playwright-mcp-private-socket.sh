#!/usr/bin/env bash
# Proves the PWTEST_SOCKETS_DIR / PWTEST_SERVER_REGISTRY redirect that bin/playwright-mcp-windows applies in
# real mode actually moves @playwright/mcp's browser.bind() socket + registry entry out of the shared defaults.
# Uses the scrap Chrome (no operator dialog). Case 1 is the control: without the redirect the socket IS in /tmp/pw-*.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo="$here/.."
pin=$(grep -oP 'PW_MCP_VERSION:-\K[0-9.]+' "$repo/bin/playwright-mcp-windows") || exit 1
tmp=$(mktemp -d); trap '"$repo/bin/win-chrome-kill" --owner-pid $$ >/dev/null 2>&1; rm -rf "$tmp"' EXIT
fails=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }

cdp=$("$repo/bin/win-chrome-ensure" --owner-pid $$ </dev/null | jq -er 'select(.ready) | .cdp_url') || { echo "FAIL scrap chrome not ready"; exit 1; }

# run_mcp <sockets_dir|""> <registry_dir|"">: one MCP session that creates the browser (bind runs there); echoes newest default-dir socket count delta
run_mcp() {
  ( [[ -n "$1" ]] && export PWTEST_SOCKETS_DIR="$1" PWTEST_SERVER_REGISTRY="$2"
    { printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}' \
        '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
        '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"browser_tabs","arguments":{"action":"list"}}}'
      sleep 12; } | timeout 40 npx -y @playwright/mcp@$pin --cdp-endpoint "$cdp" >"$tmp/out" 2>&1 & 
    sleep 9; eval "$3"; wait )
}
defsock() { find /tmp/pw-*/browser -name '*.sock' 2>/dev/null | sort; }

# 1. control: no redirect -> a new socket appears in the shared default dir while the session lives
before=$(defsock)
run_mcp "" "" 'defsock > "$tmp/during1"'
check "control: socket in default /tmp/pw-*" "[[ -n \$(comm -13 <(echo \"$before\") \"$tmp/during1\") ]]"

# 2. redirect: socket+registry land in private dirs; shared default dir gets nothing new
mkdir -m 700 "$tmp/s" "$tmp/r"; before=$(defsock); reg_before=$(ls ~/.cache/ms-playwright/b 2>/dev/null | sort)
run_mcp "$tmp/s" "$tmp/r" 'defsock > "$tmp/during2"; ls ~/.cache/ms-playwright/b 2>/dev/null | sort > "$tmp/reg2"; find "$tmp/s" -name "*.sock" > "$tmp/priv"; ls "$tmp/r" > "$tmp/privreg"'
check "redirect: socket in private dir"        "[[ -s $tmp/priv ]]"
check "redirect: registry entry in private dir" "[[ -s $tmp/privreg ]]"
check "redirect: no new default-dir socket"    "[[ -z \$(comm -13 <(echo \"$before\") $tmp/during2) ]]"
check "redirect: no new shared registry entry" "[[ -z \$(comm -13 <(echo \"$reg_before\") $tmp/reg2) ]]"

# 3. wrapper really applies it in real mode only
check "wrapper sets redirect for real"  "grep -q 'PWTEST_SOCKETS_DIR=.*PWTEST_SERVER_REGISTRY=' $repo/bin/playwright-mcp-windows"
check "wrapper dir is 0700 + cleaned"   "grep -q 'chmod 700' $repo/bin/playwright-mcp-windows && grep -q 'rm -rf \"\$PW_PRIVATE\"' $repo/bin/playwright-mcp-windows"
echo "fails=$fails"; exit $((fails>0))
