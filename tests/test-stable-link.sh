#!/usr/bin/env bash
# `npm ci` creates ~/.local/share/wsl-windows-bridge -> the checkout, and never takes a path already in use.
# Hermetic: a throwaway HOME and throwaway copies of the files npm needs; no Windows, no network.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P); repo=$(cd -- "$here/.." && pwd -P)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
tmp=$(cd -- "$tmp" && pwd -P)
fails=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }
checkout() {  # $1 = directory: a stand-in checkout holding the real package.json and link script
  mkdir -p "$1/tools" "$1/bin" "$1/.git"
  cp "$repo/tools/link-stable-path.sh" "$1/tools/"; cp "$repo/bin/win-pwsh" "$1/bin/"
  printf '{"name":"x","private":true,"scripts":%s}\n' "$(node -p 'JSON.stringify(require(process.argv[1]).scripts||{})' "$repo/package.json")" >"$1/package.json"
  printf '{"name":"x","lockfileVersion":3,"requires":true,"packages":{"":{"name":"x"}}}\n' >"$1/package-lock.json"
}
ci() { (cd "$1" && HOME="$tmp/home" npm_config_cache="$tmp/cache" npm ci --offline --no-audit --no-fund >/dev/null 2>"$tmp/err"); }
run() { HOME="$tmp/home" "$1/tools/link-stable-path.sh" 2>"$tmp/err"; }
link=$tmp/home/.local/share/wsl-windows-bridge
one="$tmp/one checkout"; two=$tmp/two; wt=$tmp/wt
checkout "$one"; checkout "$two"; checkout "$wt"; rmdir "$wt/.git"; echo 'gitdir: elsewhere' >"$wt/.git"

ci "$wt"; rc=$?
check "a linked worktree creates no link" "[[ $rc -eq 0 && ! -e '$link' && ! -L '$link' ]]"
ci "$one"; rc=$?
check "npm ci creates the link to the checkout" "[[ $rc -eq 0 && -L '$link' && '$link' -ef '$one' ]]"
run "$one"
check "a second run changes nothing and says nothing" "[[ '$link' -ef '$one' && ! -s '$tmp/err' ]]"
run "$two"; rc=$?
check "a working link to another checkout is left alone, with a note" "[[ $rc -eq 0 && '$link' -ef '$one' ]] && grep -q 'left alone' '$tmp/err'"
mv "$one" "$tmp/moved"; run "$two"
check "a dangling link is replaced" "[[ '$link' -ef '$two' ]]"
rm "$link"; mkdir "$link"; run "$two"; rc=$?
check "a real directory in the way is left alone" "[[ $rc -eq 0 && ! -L '$link' && -z \$(ls -A '$link') ]] && grep -q 'not a link' '$tmp/err'"

rm -r "$link"; mkdir "$tmp/other"; ln -s "$tmp/other" "$link"; run "$two"
check "a live link to a folder that is not a checkout is left alone" "[[ '$link' -ef '$tmp/other' ]] && grep -q 'left alone' '$tmp/err'"
rm "$link"; (cd "$tmp" && CDPATH="$tmp" HOME="$tmp/home" bash two/tools/link-stable-path.sh 2>"$tmp/err")
check "an exported CDPATH does not spoil the link" "[[ '$link' -ef '$two' && \$(readlink '$link') == '$two' ]]"
rm "$link"; env -u HOME "$two/tools/link-stable-path.sh" 2>/dev/null; rc=$?
check "no HOME: exit 0" "[[ $rc -eq 0 ]]"
rm -rf "$tmp/home/.local"; : >"$tmp/home/.local"; checkout "$tmp/three"; ci "$tmp/three"; rc=$?
check "a link that cannot be made does not break npm ci" "[[ $rc -eq 0 ]]"
echo "fails=$fails"
exit $((fails > 0))
