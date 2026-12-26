#!/usr/bin/env bash
# Create ~/.local/share/wsl-windows-bridge, the one path callers outside the repo use (README.md).
# `npm ci` runs it (package.json "prepare"), so it never fails the install and never takes a link that works.
set -u
[[ ${1-} == --help || ${1-} == -h ]] && { printf 'Usage: tools/link-stable-path.sh\nexit: 0 always; says on stderr when it leaves an existing path alone\n'; exit 0; }
root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || exit 0
[[ -n ${HOME-} ]] || exit 0
link=$HOME/.local/share/wsl-windows-bridge
[[ -f $root/.git ]] && exit 0   # a linked worktree goes away; the main checkout owns the link
if [[ -L $link && -e $link ]]; then
  [[ $link -ef $root ]] || echo "link-stable-path: $link already points elsewhere, left alone" >&2
elif [[ -e $link && ! -L $link ]]; then
  echo "link-stable-path: $link exists and is not a link, left alone" >&2
else
  mkdir -p -- "${link%/*}" && ln -sfn -- "$root" "$link" || echo "link-stable-path: could not create $link" >&2
fi
exit 0
