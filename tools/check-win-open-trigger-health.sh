#!/usr/bin/env bash
#
# Standalone liveness probe for the win-open-trigger systemd --user service. Run this after
# installing the unit, after a WSL restart, or any time mechanism-B links seem dead -- a silently
# stopped service (WSL2 vmIdleTimeout, a crash loop that exhausted Restart=on-failure) would
# reproduce the exact "clickable, zero reaction" symptom this whole feature exists to avoid.
#
# Liveness alone is NOT enough, and this probe deliberately checks more than it used to. The
# failure this service actually shipped with was: `systemd --user` does not inherit $WSL_INTEROP,
# so bin/win-pwsh (two hops down from a click) exited 69 and every real click 502'd with
# wrapper_envelope_invalid -- while the unit stayed `active` and GET /health stayed 200, i.e. while
# the old version of this probe still printed PASS. So the probe now also verifies the interop
# precondition the whole chain depends on, reported by the running process itself (its own
# $WSL_INTEROP, checked exactly as bin/win-pwsh checks it: set, and a live unix socket).

set -u

readonly PORT="${WIN_OPEN_TRIGGER_PORT:-8767}"

for required_path in /usr/bin/curl /usr/bin/systemctl /usr/bin/jq; do
  [[ -x "$required_path" ]] || {
    printf 'check-win-open-trigger-health: required executable is missing or unusable: %s\n' "$required_path" >&2
    exit 2
  }
done

if ! /usr/bin/systemctl --user is-active --quiet win-open-trigger.service; then
  printf 'FAIL: win-open-trigger.service is not active (systemctl --user status win-open-trigger.service for detail)\n' >&2
  exit 1
fi

# -s, not -sf: a 503 from /health is a real, informative answer (listener up, interop chain broken)
# and must be read, not collapsed into "did not answer".
health_response=$(/usr/bin/curl -s -m 3 -w '\n%{http_code}' "http://127.0.0.1:${PORT}/health")
curl_status=$?
health_code=${health_response##*$'\n'}
health_body=${health_response%$'\n'*}

if (( curl_status != 0 )) || [[ -z "$health_code" ]]; then
  printf 'FAIL: service reports active but did not answer GET /health within 3s on port %s\n' "$PORT" >&2
  exit 1
fi

if ! /usr/bin/jq -e 'type == "object" and (.interop_ok | type == "boolean")' <<<"$health_body" >/dev/null 2>&1; then
  printf 'FAIL: GET /health on port %s returned HTTP %s with an unrecognized body (expected the JSON health envelope): %s\n' \
    "$PORT" "$health_code" "${health_body:0:200}" >&2
  exit 1
fi

interop_ok=$(/usr/bin/jq -r '.interop_ok' <<<"$health_body")
interop_socket=$(/usr/bin/jq -r '.interop_socket // "<unset>"' <<<"$health_body")
interop_detail=$(/usr/bin/jq -r '.interop_detail // ""' <<<"$health_body")

if [[ "$interop_ok" != 'true' ]]; then
  printf 'FAIL: the service is up but its Windows-interop precondition is broken -- every click will 502 with wrapper_envelope_invalid (exit=69).\n' >&2
  printf '      WSL_INTEROP seen by the service: %s\n' "$interop_socket" >&2
  printf '      detail: %s\n' "$interop_detail" >&2
  printf '      fix: confirm the socket exists (ls -l %s), then point Environment=WSL_INTEROP= in\n' "$interop_socket" >&2
  printf '      systemd/win-open-trigger.service at a live one and `systemctl --user daemon-reload && systemctl --user restart win-open-trigger.service`.\n' >&2
  exit 1
fi

# Second, independent check of the same fact from this shell rather than from the service's own
# report -- `[[ -S ]]` on the very path the running unit pinned, so a service reporting a stale or
# implausible path is still caught here.
if [[ ! -S "$interop_socket" ]]; then
  printf 'FAIL: the service reports interop_ok but %s is not a live socket from this shell\n' "$interop_socket" >&2
  exit 1
fi

if [[ "$health_code" != '200' ]]; then
  printf 'FAIL: GET /health on port %s returned HTTP %s: %s\n' "$PORT" "$health_code" "${health_body:0:200}" >&2
  exit 1
fi

printf 'PASS: win-open-trigger.service is active and healthy on port %s (interop socket %s live)\n' \
  "$PORT" "$interop_socket"
