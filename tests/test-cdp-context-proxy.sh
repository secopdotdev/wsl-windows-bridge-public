#!/usr/bin/env bash
# Hermetic test of tools/cdp-context-proxy.mjs against a fake CDP server: every filter rule, hostile messages included.
# No Chrome, no Windows. Needs `npm ci` (ws).
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
exec node --test --test-timeout=150000 "$here/cdp-context-proxy.test.mjs"
