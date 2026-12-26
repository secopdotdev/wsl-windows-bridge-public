#!/usr/bin/env node
// Filtering CDP proxy: keeps one MCP session inside its own browser context on the shared Chrome.
//   node cdp-context-proxy.mjs <http-cdp-url> [--owner-pid PID]
// Prints one line, ws://<loopback>:<random port>/<token>, then serves it until SIGTERM or until PID is gone.
// Every client connection gets its own upstream connection and its own context (disposeOnDetach: Chrome removes it even
// if this process is killed). Default deny: what is not listed below is refused (requests) or dropped (events).
// bin/chrome-devtools-mcp-windows starts it in scrap mode; design and limits: docs/drive-windows-chrome-devtools-mcp.md.
import { randomBytes } from 'node:crypto';
import { createServer } from 'node:http';
import WebSocket, { WebSocketServer } from 'ws';

const LOOPBACK = [127, 0, 0, 1].join('.');
const SOCKET = { perMessageDeflate: false, maxPayload: 256 * 1024 * 1024 };
// Domains a session on an own target may use: they act on that target or its context. Target, Browser and Storage are never
// open-ended (see RULES: much of Storage is browser-wide, and its cookie commands reach the DEFAULT context); Extensions, PWA, SystemInfo, Cast, Tethering, Memory, ... are browser-wide, and so is what
// Tracing records (a trace taken in one tab named the URL another context loaded).
const SESSION_DOMAINS = new Set(('Accessibility Animation Audits CacheStorage Console CSS Debugger DOM DOMDebugger DOMSnapshot DOMStorage Emulation ' +
  'EventBreakpoints Fetch HeapProfiler IndexedDB Input Inspector IO LayerTree Log Media Network Overlay Page Performance ' +
  'PerformanceTimeline Profiler Runtime Security ServiceWorker WebAudio WebAuthn WebMCP').split(' '));

class Refused extends Error {}
const refuse = (why) => { throw new Refused(why); };

// Chrome puts its own extension worker and UI pages into a new context too, and their APIs are browser-wide (chrome.processes
// listed and ended other contexts' tabs). No target with such a URL is ever this session's, whatever its context.
const INTERNAL = /^(?:(?:view-source|blob|filesystem):)*(?:chrome|chrome-extension|chrome-untrusted|chrome-search|devtools):/i;
const internal = (info) => INTERNAL.test(info.url ?? '');

// One client's view of the browser: what it owns, what it may ask for, what it may hear.
// release(sessionId, parentSessionId) lets go of an attachment that is not ours.
function createFilter(main, cdpPort, release) {
  const contexts = new Set([main]);
  const targets = new Map();    // targetId -> browserContextId
  const sessions = new Map();   // sessionId -> { context, target, parent }
  const windows = new Set();

  // Browser-internal pages (discards, inspect, devtools://) list or drive other tabs, and so does the automation port's HTTP API.
  // This covers only navigations the client asks for; what a page does itself is stopped by Fetch.enable in openSession.
  const url = (value) => {
    let u;
    try { u = new URL(value); } catch { refuse('URL'); }
    if (typeof value !== 'string') refuse('URL');
    if (u.protocol === 'view-source:') return url(u.href.slice('view-source:'.length));
    const ok = u.protocol === 'http:' || u.protocol === 'https:' ? u.port !== cdpPort
      : u.protocol === 'about:' ? u.pathname === 'blank' || u.pathname === 'srcdoc'
        : ['data:', 'blob:', 'file:', 'javascript:'].includes(u.protocol);
    return ok || refuse('URL');
  };

  const owned = (info) => !internal(info) && (contexts.has(info.browserContextId) || (info.browserContextId === undefined && targets.has(info.targetId)));
  const remember = (info) => targets.set(info.targetId, info.browserContextId ?? targets.get(info.targetId));
  // A target may turn internal after it was ours: forget it and detach from it.
  const revoke = (targetId) => {
    targets.delete(targetId);
    for (const [id, s] of sessions) if (s.target === targetId) release(id, s.parent);
  };
  const ownTarget = (p) => (targets.has(p.targetId) ? p : refuse('not a target of this session'));
  const ownWindow = (p) => (windows.has(p.windowId) ? p : refuse('not a window of this session'));
  const ownContext = (id) => (contexts.has(id) ? id : refuse('not a browser context of this session'));
  // No context id means the browser's DEFAULT context, so fill in the caller's own.
  const scoped = (p, sessionId) => ({ ...p, browserContextId: p.browserContextId === undefined ? sessions.get(sessionId)?.context ?? main : ownContext(p.browserContextId) });
  const unchanged = (p) => p;
  // On a session Chrome rejects a context id here and, without one, acts on the DEFAULT context's cookies: browser level only.
  const cookies = (p, sessionId) => (sessionId === undefined ? scoped(p, sessionId) : refuse('cookie commands take no session'));

  const onSession = (p, sessionId) => (sessionId === undefined ? refuse('needs a session') : p);

  // Everything allowed without a session, and the only Target.* / Browser.* / Storage.* methods allowed at all.
  const RULES = new Map(Object.entries({
    'Target.getBrowserContexts': unchanged,
    'Target.getTargets': unchanged,
    'Target.setDiscoverTargets': unchanged,
    'Target.setAutoAttach': (p) => ({ ...p, flatten: true }),   // unflattened sessions tunnel messages this filter cannot see
    'Target.autoAttachRelated': ownTarget,
    'Target.getTargetInfo': (p, s) => (p.targetId === undefined && s ? p : ownTarget(p)),
    'Target.attachToTarget': (p) => ({ ...ownTarget(p), flatten: true }),
    'Target.detachFromTarget': (p) => (sessions.has(p.sessionId) ? { sessionId: p.sessionId } : refuse('not a session of this session')),
    'Target.activateTarget': ownTarget,
    'Target.closeTarget': ownTarget,
    'Target.createTarget': (p, s) => url(p.url) && scoped(p, s),
    'Target.createBrowserContext': () => ({ disposeOnDetach: true }),   // no proxy, no universal network access
    'Target.disposeBrowserContext': (p) => ({ browserContextId: p.browserContextId === main ? refuse('the session context') : ownContext(p.browserContextId) }),
    'Browser.getVersion': unchanged,
    'Browser.getWindowForTarget': (p, s) => (p.targetId === undefined && s ? p : ownTarget(p)),
    'Browser.getWindowBounds': ownWindow,
    'Browser.setWindowBounds': ownWindow,
    'Browser.setContentsSize': ownWindow,
    'Browser.setDownloadBehavior': scoped,
    'Browser.grantPermissions': scoped,
    'Browser.setPermission': scoped,
    'Browser.resetPermissions': scoped,
    'Storage.getCookies': cookies,
    'Storage.setCookies': cookies,
    'Storage.clearCookies': cookies,
    // Both act on the tab's own context (tests/test-devtools-isolation-live.sh); lighthouse_audit uses them.
    'Storage.clearDataForOrigin': onSession,
    'Storage.getUsageAndQuota': onSession,
  }));

  return {
    contexts,
    adopt: (targetId) => targets.set(targetId, main),

    // -> the params to forward, or throws Refused
    request(method, params = {}, sessionId) {
      if (typeof method !== 'string') refuse('no method');
      if (sessionId !== undefined && !sessions.has(sessionId)) refuse('not a session of this session');
      if (params === null || typeof params !== 'object' || Array.isArray(params)) refuse('params');
      const rule = RULES.get(method);
      if (rule) return rule(params, sessionId);
      const [domain, name] = method.split('.');
      if (sessionId === undefined || !name || !SESSION_DOMAINS.has(domain)) refuse('not allowed');
      if (params.browserContextId !== undefined) ownContext(params.browserContextId);
      if (method === 'Page.navigate' || method === 'Network.loadNetworkResource' || (method === 'Fetch.continueRequest' && params.url !== undefined)) url(params.url);
      return params;
    },

    // -> the result to hand to the client
    result(method, params, result, sessionId) {
      switch (method) {
        case 'Target.getTargets': {
          for (const info of result.targetInfos.filter(internal)) revoke(info.targetId);
          const targetInfos = result.targetInfos.filter(owned);
          targetInfos.forEach(remember);
          return { targetInfos };
        }
        case 'Target.getTargetInfo': return owned(result.targetInfo) ? result : refuse('not a target of this session');
        case 'Target.getBrowserContexts': return { browserContextIds: [...contexts].filter((id) => id !== main), defaultBrowserContextId: main };
        case 'Target.createBrowserContext': contexts.add(result.browserContextId); break;
        case 'Target.disposeBrowserContext': contexts.delete(params.browserContextId); break;
        case 'Target.createTarget': targets.set(result.targetId, params.browserContextId); break;
        case 'Target.attachToTarget':
          sessions.set(result.sessionId, { context: targets.get(params.targetId), target: params.targetId, parent: sessionId });
          break;
        case 'Browser.getWindowForTarget': windows.add(result.windowId); break;
      }
      return result;
    },

    // -> true to forward
    event({ method, params: p, sessionId }) {
      if (sessionId !== undefined && !sessions.has(sessionId)) return false;
      switch (method) {
        case 'Target.targetCreated':
        case 'Target.targetInfoChanged':
          if (internal(p.targetInfo)) revoke(p.targetInfo.targetId);
          if (!owned(p.targetInfo)) return false;
          remember(p.targetInfo);
          return true;
        case 'Target.targetDestroyed': return targets.delete(p.targetId);
        case 'Target.targetCrashed': return targets.has(p.targetId);
        case 'Target.detachedFromTarget': return sessions.delete(p.sessionId);
        case 'Target.attachedToTarget': {
          const child = sessionId !== undefined && p.targetInfo.browserContextId === undefined;   // e.g. a worker of an own page
          if (child ? internal(p.targetInfo) : !owned(p.targetInfo)) { release(p.sessionId, sessionId); return false; }
          remember(p.targetInfo);
          const context = p.targetInfo.browserContextId ?? sessions.get(sessionId)?.context ?? main;
          sessions.set(p.sessionId, { context, target: p.targetInfo.targetId, parent: sessionId });
          return true;
        }
      }
      return sessionId !== undefined && !method.startsWith('Target.') && !method.startsWith('Browser.');
    },
  };
}

const live = new Set();   // teardown functions of the open connections

// Opens the upstream connection with a fresh context and one tab in it; attach(client) then bridges the two.
async function openSession(cdpUrl) {
  const version = await (await fetch(new URL('/json/version', cdpUrl), { signal: AbortSignal.timeout(10000) })).json();
  const up = new WebSocket(version.webSocketDebuggerUrl, { ...SOCKET, handshakeTimeout: 10000 });
  const pending = new Map();
  let nextId = 0, client, filter;
  const send = (method, params, sessionId, answer) => {
    pending.set(++nextId, answer);
    up.send(JSON.stringify({ id: nextId, method, params, sessionId }));
  };
  const call = (method, params) => new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`${method} timed out`)), 10000);
    send(method, params, undefined, ({ result, error }) => { clearTimeout(timer); error ? reject(new Error(error.message)) : resolve(result); });
  });
  const reply = (id, sessionId, body) => client.readyState === WebSocket.OPEN && client.send(JSON.stringify({ id, sessionId, ...body }));
  const failure = (method, why) => {
    console.error(`cdp-context-proxy: refused ${String(method).slice(0, 80)} (${why.message})`);
    return { error: { code: -32000, message: `cdp-context-proxy refused ${method}: ${why.message}` } };
  };
  // A foreign target that paused waiting for us must be let run before we let go of it.
  const release = (sessionId, parent) => {
    send('Runtime.runIfWaitingForDebugger', {}, sessionId, () => {});
    send('Target.detachFromTarget', { sessionId }, parent, () => {});
  };

  // Declared before the handlers below: the socket can close while the session is still being set up.
  let gone;
  const teardown = () => gone ??= (async () => {
    if (up.readyState === WebSocket.OPEN) {
      await Promise.allSettled([...filter.contexts].map((id) => call('Target.disposeBrowserContext', { browserContextId: id })));
    }
    live.delete(teardown);
    up.close();
  })();

  up.on('error', () => {});
  up.on('close', () => {
    live.delete(teardown);
    client?.terminate();
    // Nothing more will be answered: fail what waits now rather than at its timeout.
    for (const answer of pending.values()) answer({ error: { message: 'the browser connection closed' } });
    pending.clear();
  });
  up.on('message', (data) => {
    const msg = JSON.parse(data);
    if (msg.id !== undefined) {
      const answer = pending.get(msg.id);
      pending.delete(msg.id);
      answer?.(msg);
    } else if (msg.method === 'Fetch.requestPaused' && msg.sessionId === undefined) {   // the block below, never the client's
      // The pattern matches the text anywhere in a URL; only a request to the port itself is failed.
      const { requestId, request } = msg.params;
      if (onPort(request?.url)) send('Fetch.failRequest', { requestId, errorReason: 'BlockedByClient' }, undefined, () => {});
      else send('Fetch.continueRequest', { requestId }, undefined, () => {});
    } else if (filter?.event(msg) && client.readyState === WebSocket.OPEN) {
      client.send(data, { binary: false });
    }
  });

  const { port } = new URL(cdpUrl);
  const onPort = (url) => { try { return new URL(url).port === port; } catch { return true; } };
  try {
    await new Promise((resolve, reject) => { up.once('open', resolve); up.once('error', reject); });
    const { browserContextId } = await call('Target.createBrowserContext', { disposeOnDetach: true });
    filter = createFilter(browserContextId, port, release);
    // The browser's own /json API lists and closes every tab, and a page can navigate to it (script, redirect, popup, frame).
    // Browser-level interception fails every such request, from any context, while this connection lives.
    await call('Fetch.enable', { patterns: [{ urlPattern: `*://*:${port}/*` }] });
    const { targetId } = await call('Target.createTarget', { url: 'about:blank', browserContextId, newWindow: true });
    filter.adopt(targetId);
  } catch (e) {
    up.terminate();   // the context goes with the connection (disposeOnDetach)
    throw e;
  }
  live.add(teardown);

  const fromClient = (data) => {
    let msg;
    try { msg = JSON.parse(data); } catch { return; }
    if (!Number.isInteger(msg?.id)) return;
    const { id, method, params = {}, sessionId } = msg;
    const session = typeof sessionId === 'string' && sessionId ? sessionId : undefined;
    let checked;
    try { checked = filter.request(method, params, sessionId); } catch (why) {
      if (!(why instanceof Refused)) throw why;
      return reply(id, session, failure(method, why));
    }
    // Only the checked fields go upstream, re-serialized: duplicate keys and extra fields never reach the browser.
    send(method, checked, session, ({ result, error }) => {
      if (error) return reply(id, session, { error });
      try { reply(id, session, { result: filter.result(method, checked, result, session) }); } catch (why) { reply(id, session, failure(method, why)); }
    });
  };

  return {
    teardown,
    attach(ws) {
      client = ws;
      client.on('message', fromClient);
      client.on('error', () => {});
      client.on('close', teardown);
    },
  };
}

const [cdpUrl, flag, ownerPid] = process.argv.slice(2);
if (!cdpUrl || (flag && (flag !== '--owner-pid' || !/^\d+$/.test(ownerPid)))) {
  console.error('usage: cdp-context-proxy.mjs <http-cdp-url> [--owner-pid PID]');
  process.exit(64);
}

const path = `/${randomBytes(24).toString('hex')}`;
const wss = new WebSocketServer({ ...SOCKET, noServer: true });
const server = createServer((req, res) => res.writeHead(404).end());
server.on('upgrade', async (req, socket, head) => {
  socket.on('error', () => {});
  // A web page always sends Origin with a WebSocket; the MCP server never does.
  if (req.url !== path || req.headers.origin !== undefined) return socket.end('HTTP/1.1 403 Forbidden\r\n\r\n');
  let session;
  try { session = await openSession(cdpUrl); } catch (e) {
    console.error(`cdp-context-proxy: no browser session: ${e.message}`);
    return socket.end('HTTP/1.1 502 Bad Gateway\r\n\r\n');
  }
  if (socket.destroyed) return session.teardown();
  socket.once('close', () => session.teardown());
  wss.handleUpgrade(req, socket, head, (ws) => session.attach(ws));
});
server.listen(0, LOOPBACK, () => console.log(`ws://${LOOPBACK}:${server.address().port}${path}`));

let stopping = false;
async function stop() {
  if (stopping) return;
  stopping = true;
  server.close();
  await Promise.race([Promise.allSettled([...live].map((t) => t())), new Promise((r) => setTimeout(r, 2000))]);
  process.exit(0);
}
for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(signal, stop);
if (ownerPid) setInterval(() => { try { process.kill(Number(ownerPid), 0); } catch { stop(); } }, 500);
