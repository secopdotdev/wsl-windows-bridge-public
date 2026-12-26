#!/usr/bin/env node
// scripts/win-open-trigger-server.mjs
//
// Loopback HTTP trigger for bin/win-open-url. GET /open?u=<url-encoded target>
// validates the target against a strict allowlist, shells out to bin/win-open-url via an argv
// array (never a shell string -- no injection surface), and returns a small self-describing HTML
// page. Never issues a redirect -- a 3xx would just re-hand the browser a fresh link to
// dispatch, reintroducing the exact scheme-dispatch problem this server exists to route around.
//
// Test-only override seams (unset in normal operation):
//   WIN_OPEN_TRIGGER_PORT           - listen port (default 8767)
//   WIN_OPEN_TRIGGER_WOU_OVERRIDE   - path to substitute for bin/win-open-url (a capture stub)

import http from 'node:http';
import fs from 'node:fs';
import { execFile } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));

const PORT = Number(process.env.WIN_OPEN_TRIGGER_PORT || 8767);
const HOST = '127.0.0.1'; // never 0.0.0.0 -- same-host trigger only, see bin/win-open-trigger-server --help
const WOU_BIN = process.env.WIN_OPEN_TRIGGER_WOU_OVERRIDE
  || path.join(__dirname, '..', 'bin', 'win-open-url');

// Exactly the shapes bin/win-open-url itself already accepts (http(s)://, or a bare path it
// normalizes) -- kept in sync deliberately rather than re-deriving a separate notion of "valid
// target". Anything else is rejected here with 400 before win-open-url is ever invoked.
//
// The body class is [^\x00-\x1f\x7f] -- "any character except a C0 control or DEL" -- deliberately
// NOT \S, for two measured reasons:
//   1. \S matches NUL. A target carrying \x00 passed the old allowlist, reached execFile, and Node
//      rejected the argv value with ERR_INVALID_ARG_VALUE (thrown synchronously out of the request
//      handler on node v24) -- which killed the process. Excluding control characters here is the
//      real fix; the try/catch + uncaughtException handler below are defense-in-depth.
//   2. \S rejects every target containing a space, so `C:\Program Files\...` and
//      `/mnt/c/Users/Jane Doe/...` 400'd even though bin/win-open-url handles them correctly
//      (argv-passed, `'`-doubled, spliced into `-FilePath '...'` -- nothing downstream re-splits on
//      whitespace). Spaces are therefore allowed.
// Still fully anchored (^...$, and JS `$` does not permit a trailing newline), and the bare
// host-relative shape bin/win-open-url deliberately refuses (`wsl.localhost/...` -- no leading `/`,
// no drive letter) still fails to match here too.
const ALLOWED_TARGET =
  /^(?:https?:\/\/[^\x00-\x1f\x7f]+|\/mnt\/[^\x00-\x1f\x7f]+|\/home\/[^\x00-\x1f\x7f]+|[A-Za-z]:[\\/][^\x00-\x1f\x7f]*)$/;

// A click must not run a program. Windows starts whatever handler a file name calls for (.exe, .bat, .ps1, .lnk, ... simply run),
// so a local target is opened only if it is a folder or a file of a type on this list. http(s) links go to the browser.
const OPENABLE_FILE = /\.(?:txt|md|log|csv|tsv|json|yaml|yml|xml|pdf|png|jpe?g|gif|webp|bmp|svg|html?|docx|xlsx|pptx|odt|ods|odp|mp3|mp4|wav|zip)$/i;

// Where WSL mounts the Windows drives. WIN_OPEN_TRIGGER_DRIVE_ROOT is a test-only override, unset in normal operation.
const DRIVE_ROOT = process.env.WIN_OPEN_TRIGGER_DRIVE_ROOT || '/mnt';

// The target to hand to bin/win-open-url, or null when it must be refused. A local target is followed to the real file first, and
// that file is what is judged and handed on: the wslpath call in bin/win-open-url follows links, so a "doc.txt" that links to a
// .bat would otherwise be checked as a document and run as a program.
function openableTarget(target) {
  if (/^https?:\/\//.test(target)) return target;
  const drive = /^([A-Za-z]):[\\/](.*)$/.exec(target);
  let real, stat;
  try {
    real = fs.realpathSync.native(drive ? `${DRIVE_ROOT}/${drive[1].toLowerCase()}/${drive[2].replaceAll('\\', '/')}` : target);
    stat = fs.statSync(real);
  } catch {
    return null;   // absent or unresolvable: nothing to judge, and Windows may try other names for an absent file
  }
  // U+FFFD stands for bytes that are not UTF-8, so the string no longer names the file that was found. The path becomes a
  // file:/// URL, where %, # and ? can change which file is meant. Windows drops a dot or space that ends a name. On a Windows
  // drive ":" names a stream.
  if (/[\uFFFD%#?]/.test(real) || /[. ](\/|$)/.test(real)) return null;
  if (real.startsWith(`${DRIVE_ROOT}/`) && real.includes(':')) return null;
  // The trailing separator keeps Windows from starting a "name.exe" that lies beside the folder "name".
  if (stat.isDirectory()) return real.endsWith('/') ? real : `${real}/`;
  return stat.isFile() && OPENABLE_FILE.test(real) ? real : null;
}

// Request-origin guard for /open. This endpoint is ShellExecute-backed: a hit on it opens
// something in the operator's real Windows session. Binding 127.0.0.1 keeps the network out, but
// it does NOT keep out a browser running on this same host -- any page the operator visits can
// issue `GET http://localhost:8767/open?u=C:\...` as a plain subresource (<img src=...>), and a
// browser may ship no Local/Private Network Access blocking at all. The
// three checks below, in the order they are applied:
//
//   Host      -- must be exactly a loopback name on this port. This is the DNS-rebinding defeat:
//                an attacker-controlled name that resolves to 127.0.0.1 still sends its own name in
//                the Host header, so the request is refused before it can be executed OR its
//                response body read (and that body may echo a secret-bearing URL, win-open-url:43).
//   Sec-Fetch-Site -- rejected unless `none` (a top-level navigation the user performed) or
//                `same-origin`. A browser-issued subresource/cross-site request carries
//                `cross-site` / `same-site` and is refused. The header is browser-set and cannot be
//                forged by page script.
//   Origin    -- rejected when present and not `null`. A plain top-level GET navigation sends no
//                Origin at all, so a real operator click is unaffected.
//
// False-rejection analysis for the one path that must keep working -- an operator clicking a
// rendered `http://localhost:8767/open?u=...` link: that is a top-level navigation, which sends
// `Sec-Fetch-Site: none`, no `Origin`, and `Host: localhost:8767`. All three checks pass. The same
// holds for `curl` (no Sec-Fetch-*, no Origin, Host set from the URL) and for the health probe.
// Residual risk, stated plainly: this stops browsers, not arbitrary local code. A local process
// that can already run commands as this user can set any header it likes and reach the endpoint.
const ALLOWED_HOST_NAMES = new Set(['127.0.0.1', 'localhost', '[::1]']);

function hostHeaderAllowed(hostHeader) {
  if (typeof hostHeader !== 'string' || hostHeader === '') return false;
  const m = /^(\[[0-9A-Fa-f:.]+\]|[^:]+)(?::(\d{1,5}))?$/.exec(hostHeader.trim());
  if (m === null) return false;
  const port = m[2] === undefined ? 80 : Number(m[2]);
  return ALLOWED_HOST_NAMES.has(m[1].toLowerCase()) && port === PORT;
}

// Returns null when the request may proceed, or a short human-readable reason when it must 403.
function originGuardRejection(req) {
  if (!hostHeaderAllowed(req.headers.host)) {
    return `Host header is not a loopback address on port ${PORT} (got: ${req.headers.host ?? '<absent>'}).`;
  }
  const site = req.headers['sec-fetch-site'];
  if (site !== undefined && site !== 'none' && site !== 'same-origin') {
    return `Sec-Fetch-Site is ${site} -- only a direct navigation (none) or a same-origin request is accepted.`;
  }
  const origin = req.headers.origin;
  if (origin !== undefined && origin !== 'null') {
    return `Origin header is present (${origin}) -- this endpoint accepts only direct navigations.`;
  }
  return null;
}

// The precondition bin/win-pwsh itself enforces two hops down (win-pwsh:92-97): $WSL_INTEROP must
// be set AND be a live unix socket, or it exits 69 and every open fails with
// wrapper_envelope_invalid. Checked here, in this process's own environment, so /health reports the
// interop chain rather than just "the listener is up".
function interopStatus() {
  const socket = process.env.WSL_INTEROP || '';
  if (socket === '') {
    return { ok: false, socket: null, detail: 'WSL_INTEROP is unset for this process' };
  }
  try {
    if (!fs.statSync(socket).isSocket()) {
      return { ok: false, socket, detail: `WSL_INTEROP exists but is not a socket: ${socket}` };
    }
  } catch (err) {
    return { ok: false, socket, detail: `WSL_INTEROP socket is not reachable: ${err.message}` };
  }
  return { ok: true, socket, detail: 'WSL_INTEROP points at a live socket' };
}

function escapeHtml(s) {
  return String(s)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');
}

function page(title, bodyHtml) {
  return `<!doctype html><html><head><meta charset="utf-8"><title>${escapeHtml(title)}</title></head>` +
    `<body style="font-family:sans-serif;max-width:40em;margin:3em auto">${bodyHtml}</body></html>`;
}

function sendHtml(res, status, title, bodyHtml) {
  const body = page(title, bodyHtml);
  res.writeHead(status, { 'Content-Type': 'text/html; charset=utf-8', 'Content-Length': Buffer.byteLength(body) });
  res.end(body);
}

const server = http.createServer((req, res) => {
  let url;
  try {
    url = new URL(req.url, `http://${HOST}:${PORT}`);
  } catch {
    sendHtml(res, 400, 'Bad request', '<p>Malformed request URL.</p>');
    return;
  }

  if (req.method !== 'GET') {
    sendHtml(res, 405, 'Method not allowed', '<p>Only GET is supported.</p>');
    return;
  }

  if (url.pathname === '/health') {
    // Liveness alone is not health here. The failure this endpoint exists to catch is the one this
    // service actually hit: systemd --user does not inherit $WSL_INTEROP, so every click 502'd with
    // wrapper_envelope_invalid ... exit=69 while the process stayed up and /health stayed 200. So
    // /health also reports the interop precondition two hops down (win-open-url -> win-pwsh), and
    // returns 503 when it is not satisfied. See systemd/win-open-trigger.service.
    const interop = interopStatus();
    const body = JSON.stringify({
      ok: interop.ok,
      listening: true,
      interop_socket: interop.socket,
      interop_ok: interop.ok,
      interop_detail: interop.detail,
    });
    res.writeHead(interop.ok ? 200 : 503, {
      'Content-Type': 'application/json',
      'Content-Length': Buffer.byteLength(body),
    });
    res.end(body);
    return;
  }

  if (url.pathname !== '/open') {
    sendHtml(res, 404, 'Not found', '<p>Unknown route.</p>');
    return;
  }

  const guardRejection = originGuardRejection(req);
  if (guardRejection !== null) {
    sendHtml(res, 403, 'Request refused',
      '<p>This endpoint accepts only a direct loopback request from this host (a link you clicked, ' +
      'or a local command-line call). Nothing was opened.</p>' +
      `<p>reason: <code>${escapeHtml(guardRejection)}</code></p>`);
    return;
  }

  const target = url.searchParams.get('u');
  if (!target) {
    sendHtml(res, 400, 'Missing target', '<p>Missing required <code>u</code> query parameter.</p>');
    return;
  }

  if (!ALLOWED_TARGET.test(target)) {
    sendHtml(res, 400, 'Target rejected',
      '<p>Target does not match the allowed shape (an http(s):// URL, or a /mnt/, /home/, or ' +
      `C:\\ path). Nothing was opened.</p><p>Received: <code>${escapeHtml(target)}</code></p>`);
    return;
  }

  const openable = openableTarget(target);
  if (openable === null) {
    sendHtml(res, 400, 'Target rejected',
      '<p>A link opens only web addresses, and existing folders and document or media files, never a program or ' +
      `script. Nothing was opened.</p><p>Received: <code>${escapeHtml(target)}</code></p>`);
    return;
  }

  // Defense-in-depth around the exec. The allowlist above is the real guard against the known
  // process-killing input (a control character in the argv value, which execFile rejects with
  // ERR_INVALID_ARG_VALUE -- synchronously on node v24, asynchronously on some earlier lines);
  // this try/catch exists so that ANYTHING that throws here becomes a 502 for one request instead
  // of an uncaught exception that takes the listener down and burns systemd's restart budget.
  try {
    execFile(WOU_BIN, [openable], { timeout: 15000 }, (err, stdout, stderr) => {
      try {
        respondToOpen(res, target, err, stdout, stderr);
      } catch (cbErr) {
        process.stderr.write(`win-open-trigger-server: response failed: ${cbErr.message}\n`);
        if (!res.headersSent) {
          sendHtml(res, 502, 'Open failed',
            `<p>Internal error while handling the result.</p><p><code>${escapeHtml(cbErr.message)}</code></p>`);
        }
      }
    });
  } catch (execErr) {
    process.stderr.write(`win-open-trigger-server: exec refused: ${execErr.message}\n`);
    sendHtml(res, 502, 'Open failed',
      '<p>bin/win-open-url could not be invoked for that target. Nothing was opened.</p>' +
      `<p>detail: <code>${escapeHtml(execErr.message)}</code></p>`);
  }
});

// Renders the outcome of one bin/win-open-url invocation. Unchanged behaviour, lifted out of the
// callback only so the callback body can sit inside a try/catch without reindenting it.
function respondToOpen(res, target, err, stdout, stderr) {
  let envelope = null;
  try { envelope = JSON.parse(stdout); } catch { /* fall through, envelope stays null */ }

  if (envelope && envelope.opened === true) {
    sendHtml(res, 200, 'Opened',
      `<p>Opened &#10003;</p><p><code>${escapeHtml(envelope.url || target)}</code></p>` +
      `<p>reason: <code>${escapeHtml(envelope.reason || '')}</code></p>`);
    return;
  }

  const reason = envelope?.reason ?? 'unknown';
  const detail = envelope?.detail ?? (stderr || (err ? err.message : ''));
  sendHtml(res, 502, 'Open failed',
    '<p>bin/win-open-url did not report success.</p>' +
    `<p>reason: <code>${escapeHtml(reason)}</code></p>` +
    `<p>detail: <code>${escapeHtml(detail)}</code></p>`);
}

// Last-resort net. A single malformed request must never be able to take the listener down: an
// exit here would burn one of systemd's five restarts inside StartLimitIntervalSec, and five of
// them leave the unit `failed` until a manual `systemctl --user reset-failed`. Log and stay up.
process.on('uncaughtException', (err) => {
  process.stderr.write(`win-open-trigger-server: uncaught exception (staying up): ${err.stack || err.message}\n`);
});
process.on('unhandledRejection', (err) => {
  process.stderr.write(`win-open-trigger-server: unhandled rejection (staying up): ${err}\n`);
});

server.on('error', (err) => {
  process.stderr.write(`win-open-trigger-server: listen failed: ${err.message}\n`);
  process.exit(1);
});

server.listen(PORT, HOST, () => {
  process.stderr.write(`win-open-trigger-server: listening on http://${HOST}:${PORT}\n`);
});

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {
    server.close(() => process.exit(0));
  });
}
