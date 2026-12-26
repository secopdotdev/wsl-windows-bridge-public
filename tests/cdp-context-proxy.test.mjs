// Hermetic: tools/cdp-context-proxy.mjs against a fake CDP server. No Chrome, no network beyond loopback.
// Run through tests/test-cdp-context-proxy.sh.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { fileURLToPath } from 'node:url';
import { once } from 'node:events';
import WebSocket, { WebSocketServer } from 'ws';

const PROXY = process.env.CDP_PROXY_UNDER_TEST || fileURLToPath(new URL('../tools/cdp-context-proxy.mjs', import.meta.url));
const LOOP = [127, 0, 0, 1].join('.');
const until = async (cond, what, ms = 15000) => {
  const end = Date.now() + ms;
  while (!cond()) {
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await new Promise((r) => setTimeout(r, 5));
  }
};
const settle = () => new Promise((r) => setTimeout(r, 60));

// A fake browser: every upstream connection records what it received; FOREIGN / DEF stand for other agents and the default context.
async function fakeChrome() {
  const conns = [];
  let contexts = 0, ids = 0;
  const state = {};   // mode: 'refuse' the socket, 'drop' it on the first command, or answer createTarget with an 'error'
  const closed = createServer().listen(0, LOOP);   // a port that refuses once this is closed
  await once(closed, 'listening');
  const dead = closed.address().port;
  closed.close();
  const http = createServer((req, res) => {
    if (req.url !== '/json/version') return res.writeHead(404).end();
    res.end(JSON.stringify({ webSocketDebuggerUrl: `ws://${LOOP}:${state.mode === 'refuse' ? dead : http.address().port}/devtools/browser/x` }));
  });
  const wss = new WebSocketServer({ server: http });
  wss.on('connection', (ws) => {
    const c = { ws, got: [], raw: [], own: [], extra: [], closed: false, emit: (m) => ws.send(JSON.stringify(m)) };
    conns.push(c);
    ws.on('close', () => { c.closed = true; });
    ws.on('message', (data) => {
      const m = JSON.parse(data);
      c.raw.push(String(data));
      c.got.push(m);
      if (state.mode === 'drop') return ws.terminate();
      if (state.mode === 'error' && m.method === 'Target.createTarget') return c.emit({ id: m.id, error: { code: -32000, message: 'no window' } });
      let result = {};
      if (m.method === 'Target.createBrowserContext') { const id = `CTX${++contexts}`; c.own.push(id); result = { browserContextId: id }; }
      if (m.method === 'Target.createTarget') result = { targetId: `T-${m.params.browserContextId}-${++ids}` };
      if (m.method === 'Target.getTargets') result = { targetInfos: [
        info(`mine-${c.own[0]}`, c.own[0]), info('theirs', 'FOREIGN'), info('users', 'DEF'), { targetId: 'browser', type: 'browser' }, ...c.extra] };
      if (m.method === 'Target.getTargetInfo') result = { targetInfo: info(m.params.targetId, 'FOREIGN') };
      if (m.method === 'Target.getBrowserContexts') result = { browserContextIds: [...c.own, 'FOREIGN'], defaultBrowserContextId: 'DEF' };
      if (m.method === 'Target.attachToTarget') result = { sessionId: `S-${m.params.targetId}` };
      if (m.method === 'Browser.getWindowForTarget') result = { windowId: 7, bounds: {} };
      c.emit({ id: m.id, ...(m.sessionId ? { sessionId: m.sessionId } : {}), result });
    });
  });
  http.listen(0, LOOP);
  await once(http, 'listening');
  return {
    conns, state, url: `http://${LOOP}:${http.address().port}`, port: http.address().port,
    close: () => { for (const c of conns) c.ws.terminate(); wss.close(); http.close(); },
  };
}
const info = (targetId, browserContextId, type = 'page') => ({ targetId, type, title: targetId, url: 'about:blank', attached: false, browserContextId });

async function startProxy(t, chrome, extra = []) {
  const p = spawn(process.execPath, [PROXY, chrome.url, ...extra], { stdio: ['ignore', 'pipe', 'pipe'] });
  p.log = '';
  p.stderr.on('data', (d) => { p.log += d; });
  t.after(() => p.kill('SIGKILL'));
  let out = '';
  p.stdout.on('data', (d) => { out += d; });
  await until(() => out.includes('\n') || p.exitCode !== null, 'the proxy to print its endpoint');
  assert.ok(out.includes('\n'), `no endpoint; stderr: ${p.log}`);
  return { proc: p, ws: out.trim() };
}

async function connect(url, options) {
  const ws = new WebSocket(url, options);
  const inbox = [];
  ws.on('message', (d) => inbox.push(JSON.parse(d)));
  await once(ws, 'open');
  let id = 0;
  const call = async (method, params, sessionId) => {
    const i = ++id;
    ws.send(JSON.stringify({ id: i, method, params, sessionId }));
    await until(() => inbox.some((m) => m.id === i), `reply to ${method}`);
    return inbox.find((m) => m.id === i);
  };
  return { ws, inbox, call, events: (name) => inbox.filter((m) => m.method === name) };
}

// One proxy, one client, with the client's own tab known and a session attached to it.
async function setup(t) {
  const chrome = await fakeChrome();
  t.after(() => chrome.close());
  const proxy = await startProxy(t, chrome);
  const client = await connect(proxy.ws);
  const up = chrome.conns[0];
  const ctx = up.own[0];
  const own = `mine-${ctx}`;
  await client.call('Target.getTargets');
  const session = (await client.call('Target.attachToTarget', { targetId: own, flatten: true })).result.sessionId;
  const sent = (method) => up.got.filter((m) => m.method === method);
  return { chrome, proxy, client, up, ctx, own, session, sent };
}

const refused = (reply, what) => assert.ok(reply.error && /refused/.test(reply.error.message), `${what} must be refused, got ${JSON.stringify(reply)}`);
const allowed = (reply, what) => assert.ok(!reply.error, `${what} must be allowed, got ${JSON.stringify(reply.error)}`);

test('endpoint: loopback, random port, unguessable token; wrong path, Origin header and plain HTTP are rejected', async (t) => {
  const chrome = await fakeChrome();
  t.after(() => chrome.close());
  const { ws } = await startProxy(t, chrome);
  const u = new URL(ws);
  assert.equal(u.protocol, 'ws:');
  assert.equal(u.hostname, LOOP);
  assert.match(u.pathname, /^\/[0-9a-f]{32,}$/);
  assert.notEqual(new URL((await startProxy(t, chrome)).ws).pathname, u.pathname);
  for (const [bad, opts] of [
    [`ws://${u.host}/`, {}], [`ws://${u.host}/${'0'.repeat(u.pathname.length - 1)}`, {}], [`${ws}/x`, {}],
    [ws, { headers: { origin: 'http://evil.example' } }], [ws, { headers: { origin: 'null' } }],
  ]) {
    const sock = new WebSocket(bad, opts);
    const outcome = await new Promise((res) => { sock.on('open', () => res('open')); sock.on('error', () => res('rejected')); });
    assert.equal(outcome, 'rejected', `${bad} ${JSON.stringify(opts)}`);
  }
  for (const path of ['/json/version', '/json/list', u.pathname]) assert.equal((await fetch(`http://${u.host}${path}`)).status, 404);
  assert.equal(chrome.conns.length, 0, 'a rejected client must not reach the browser');
});

test('each connection gets its own disposable context with one tab; clients do not share', async (t) => {
  const chrome = await fakeChrome();
  t.after(() => chrome.close());
  const { ws } = await startProxy(t, chrome);
  const a = await connect(ws);
  const b = await connect(ws);
  const [ua, ub] = chrome.conns;
  for (const up of [ua, ub]) {
    assert.deepEqual(up.got[0], { id: up.got[0].id, method: 'Target.createBrowserContext', params: { disposeOnDetach: true } });
    assert.equal(up.got[1].method, 'Fetch.enable', 'the automation port is blocked before the first tab exists');
    assert.equal(up.got[2].method, 'Target.createTarget');
    assert.deepEqual(up.got[2].params, { url: 'about:blank', browserContextId: up.own[0], newWindow: true });
  }
  assert.notEqual(ua.own[0], ub.own[0]);
  refused(await b.call('Target.closeTarget', { targetId: `mine-${ua.own[0]}` }), "B closing A's tab");
  ub.emit({ method: 'Target.targetCreated', params: { targetInfo: info('a-tab', ua.own[0]) } });
  await settle();
  assert.equal(b.events('Target.targetCreated').length, 0);
  a.ws.close();
  await until(() => ua.closed, "A's upstream to close");
  assert.equal(ub.closed, false);
});

test('results are filtered: targets and contexts of others do not exist', async (t) => {
  const { client, up, ctx, own } = await setup(t);
  const list = (await client.call('Target.getTargets')).result.targetInfos;
  assert.deepEqual(list.map((x) => x.targetId), [own]);
  assert.deepEqual((await client.call('Target.getBrowserContexts')).result, { browserContextIds: [], defaultBrowserContextId: ctx });
  refused(await client.call('Target.getTargetInfo', { targetId: 'theirs' }), 'getTargetInfo(theirs)');
  refused(await client.call('Target.getTargetInfo', { targetId: own }), 'a reply describing a foreign target');
  refused(await client.call('Target.getTargetInfo', {}), 'getTargetInfo of the browser itself');
  assert.equal(up.got.filter((m) => m.method === 'Target.getTargetInfo').length, 1);
});

test('events: only those of own targets and sessions arrive', async (t) => {
  const { client, up, ctx, session } = await setup(t);
  for (const [who, context] of [['theirs', 'FOREIGN'], ['users', 'DEF']]) {
    for (const sessionId of [undefined, session]) {
      up.emit({ sessionId, method: 'Target.targetCreated', params: { targetInfo: info(who, context) } });
      up.emit({ sessionId, method: 'Target.targetInfoChanged', params: { targetInfo: info(who, context) } });
    }
    up.emit({ method: 'Target.targetCrashed', params: { targetId: who, status: 'x', errorCode: 1 } });
    up.emit({ method: 'Target.targetDestroyed', params: { targetId: who } });
  }
  up.emit({ method: 'Target.targetCreated', params: { targetInfo: { targetId: 'nocontext', type: 'other' } } });
  up.emit({ sessionId: session, method: 'Target.targetCreated', params: { targetInfo: { targetId: 'nocontext2', type: 'other' } } });
  up.emit({ method: 'Target.receivedMessageFromTarget', params: { sessionId: 'S-theirs', message: '{}' } });
  up.emit({ method: 'Browser.downloadWillBegin', params: { url: 'https://secret.example' } });
  up.emit({ method: 'Storage.cacheStorageContentUpdated', params: {} });
  up.emit({ method: 'Tracing.dataCollected', params: { value: ['secret'] } });
  up.emit({ sessionId: 'S-theirs', method: 'Page.frameNavigated', params: {} });
  up.emit({ sessionId: session, method: 'Browser.downloadProgress', params: {} });
  up.emit({ method: 'Target.detachedFromTarget', params: { sessionId: 'S-theirs', targetId: 'theirs' } });
  await settle();
  assert.deepEqual(client.inbox.filter((m) => m.method && m.method !== 'Target.attachedToTarget'), []);

  up.emit({ method: 'Target.targetCreated', params: { targetInfo: info('popup', ctx) } });
  up.emit({ method: 'Target.targetInfoChanged', params: { targetInfo: info('popup', ctx) } });
  up.emit({ method: 'Target.targetCrashed', params: { targetId: 'popup' } });
  up.emit({ method: 'Target.targetDestroyed', params: { targetId: 'popup' } });
  up.emit({ sessionId: session, method: 'Page.loadEventFired', params: { timestamp: 1 } });
  up.emit({ method: 'Target.detachedFromTarget', params: { sessionId: session } });
  await until(() => client.events('Target.detachedFromTarget').length === 1, 'own events');
  assert.deepEqual(client.inbox.filter((m) => m.method).map((m) => m.method).slice(-6), [
    'Target.targetCreated', 'Target.targetInfoChanged', 'Target.targetCrashed', 'Target.targetDestroyed', 'Page.loadEventFired', 'Target.detachedFromTarget']);
  refused(await client.call('Page.reload', {}, session), 'a detached session');
});

test('auto-attach to a foreign target is resumed and detached, never forwarded', async (t) => {
  const { client, up, ctx, session, sent } = await setup(t);
  const attached = (sessionId, targetInfo, parent) => up.emit({ sessionId: parent, method: 'Target.attachedToTarget', params: { sessionId, targetInfo, waitingForDebugger: true } });
  attached('F1', info('theirs', 'FOREIGN'));
  attached('F2', info('users', 'DEF', 'tab'));
  attached('F3', { targetId: 'noctx', type: 'service_worker' });
  attached('F4', info('theirs-child', 'FOREIGN', 'iframe'), session);
  await until(() => sent('Target.detachFromTarget').length === 4, 'four detaches');
  await settle();
  for (const [s, parent] of [['F1'], ['F2'], ['F3'], ['F4', session]]) {
    const resume = up.got.findIndex((m) => m.method === 'Runtime.runIfWaitingForDebugger' && m.sessionId === s);
    const detach = up.got.findIndex((m) => m.method === 'Target.detachFromTarget' && m.params.sessionId === s);
    assert.ok(resume >= 0 && resume < detach, `${s}: resumed before detached`);
    assert.equal(up.got[detach].sessionId, parent);
    refused(await client.call('Runtime.evaluate', { expression: '1' }, s), `commands on ${s}`);
  }
  assert.equal(client.events('Target.attachedToTarget').filter((m) => m.params.sessionId.startsWith('F')).length, 0);
  assert.equal(client.inbox.filter((m) => m.id && !m.result && !m.error).length, 0);

  attached('C1', { targetId: 'worker', type: 'worker' }, session);   // a child of an own session may lack a context id
  attached('C2', info('popup', ctx));
  await until(() => client.events('Target.attachedToTarget').some((m) => m.params.sessionId === 'C2'), 'own attach events');
  allowed(await client.call('Runtime.enable', {}, 'C1'), 'own child session');
  allowed(await client.call('Runtime.enable', {}, 'C2'), 'own auto-attached session');
});

test('targets of others cannot be attached, activated, closed or queried by id', async (t) => {
  const { client, up, own, session } = await setup(t);
  const cases = ['Target.attachToTarget', 'Target.activateTarget', 'Target.closeTarget', 'Target.autoAttachRelated', 'Browser.getWindowForTarget'];
  const before = up.got.length;
  for (const method of cases) for (const targetId of ['theirs', 'users', 'never-seen', undefined, 5, null]) for (const s of [undefined, session]) {
    if (method === 'Browser.getWindowForTarget' && targetId === undefined && s) continue;   // means "my own window"
    refused(await client.call(method, { targetId }, s), `${method}(${targetId}) session=${s}`);
  }
  assert.equal(up.got.length, before, 'none of them reached the browser');
  for (const method of cases) allowed(await client.call(method, { targetId: own }), `${method}(own)`);
  refused(await client.call('Target.detachFromTarget', { sessionId: 'S-theirs' }), 'detaching a foreign session');
  refused(await client.call('Target.detachFromTarget', { targetId: 'theirs' }), 'detaching by foreign target id');
  refused(await client.call('Target.detachFromTarget', {}), 'detaching nothing in particular');
  allowed(await client.call('Target.detachFromTarget', { sessionId: session }), 'detaching own session');
});

test('flatten is forced, so no message can be tunnelled inside another', async (t) => {
  const { client, own, sent } = await setup(t);
  await client.call('Target.attachToTarget', { targetId: own, flatten: false });
  await client.call('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: false });
  await client.call('Target.autoAttachRelated', { targetId: own, waitForDebuggerOnStart: false, flatten: false });
  for (const m of [...sent('Target.attachToTarget'), ...sent('Target.setAutoAttach')]) assert.equal(m.params.flatten, true);
});

test('createTarget, createBrowserContext and disposeBrowserContext stay inside the session', async (t) => {
  const { client, up, ctx, sent } = await setup(t);
  for (const bad of ['FOREIGN', 'DEF', '', null, 5, ['FOREIGN']]) refused(await client.call('Target.createTarget', { url: 'about:blank', browserContextId: bad }), `createTarget in ${JSON.stringify(bad)}`);
  const made = (await client.call('Target.createTarget', { url: 'about:blank' })).result.targetId;
  assert.equal(sent('Target.createTarget').at(-1).params.browserContextId, ctx);
  allowed(await client.call('Target.closeTarget', { targetId: made }), 'closing what it created');

  const sub = (await client.call('Target.createBrowserContext', { originsWithUniversalNetworkAccess: ['x'], proxyServer: 'evil:1', disposeOnDetach: false })).result.browserContextId;
  assert.deepEqual(sent('Target.createBrowserContext').at(-1).params, { disposeOnDetach: true });
  allowed(await client.call('Target.createTarget', { url: 'about:blank', browserContextId: sub }), 'createTarget in own second context');
  assert.deepEqual((await client.call('Target.getBrowserContexts')).result.browserContextIds, [sub]);
  for (const bad of ['FOREIGN', 'DEF', ctx, undefined]) refused(await client.call('Target.disposeBrowserContext', { browserContextId: bad }), `dispose ${bad}`);
  assert.equal(sent('Target.disposeBrowserContext').length, 0);
  allowed(await client.call('Target.disposeBrowserContext', { browserContextId: sub }), 'dispose own second context');
  refused(await client.call('Target.createTarget', { url: 'about:blank', browserContextId: sub }), 'a disposed context');
});

test('cookie, permission and download commands are bound to an own context', async (t) => {
  const { client, up, ctx, session } = await setup(t);
  const methods = ['Storage.getCookies', 'Storage.setCookies', 'Storage.clearCookies', 'Browser.setDownloadBehavior', 'Browser.grantPermissions', 'Browser.setPermission', 'Browser.resetPermissions'];
  // on a session, Chrome applies a Storage cookie command without a context id to the DEFAULT context: refused outright
  for (const method of methods.filter((m) => m.startsWith('Storage.'))) {
    const before = up.got.length;
    for (const params of [undefined, {}, { browserContextId: ctx }]) refused(await client.call(method, params, session), `session ${method}`);
    assert.equal(up.got.length, before);
  }
  for (const method of methods) for (const s of method.startsWith('Storage.') ? [undefined] : [undefined, session]) {
    for (const bad of ['FOREIGN', 'DEF', '', null, 5]) refused(await client.call(method, { browserContextId: bad }, s), `${method} ${JSON.stringify(bad)}`);
    allowed(await client.call(method, {}, s), method);
    assert.equal(up.got.at(-1).params.browserContextId, ctx, `${method}: no context id means the browser default, so it is filled in`);
    allowed(await client.call(method, undefined, s), `${method} without params`);
    assert.equal(up.got.at(-1).params.browserContextId, ctx);
  }
  // a session of a second context gets that context, not the first
  const sub = (await client.call('Target.createBrowserContext')).result.browserContextId;
  const t2 = (await client.call('Target.createTarget', { url: 'about:blank', browserContextId: sub })).result.targetId;
  const s2 = (await client.call('Target.attachToTarget', { targetId: t2 })).result.sessionId;
  allowed(await client.call('Browser.setPermission', {}, s2), 'setPermission in the second context');
  assert.equal(up.got.at(-1).params.browserContextId, sub);
});

test('session-level Storage: only the clearing and usage calls verified to stay in the context; the rest is refused', async (t) => {
  const { client, up, session } = await setup(t);
  for (const method of ['Storage.clearDataForOrigin', 'Storage.getUsageAndQuota']) allowed(await client.call(method, { origin: 'http://a.test' }, session), method);
  const before = up.got.length;
  for (const method of ['Storage.clearDataForStorageKey', 'Storage.clearTrustTokens', 'Storage.getTrustTokens', 'Storage.runBounceTrackingMitigations',
    'Storage.sendPendingAttributionReports', 'Storage.clearSharedStorageEntries', 'Storage.getInterestGroupDetails', 'Storage.someFutureMethod']) {
    refused(await client.call(method, {}, session), `session ${method}`);
  }
  for (const method of ['Storage.clearDataForOrigin', 'Storage.getUsageAndQuota']) refused(await client.call(method, {}), `browser-level ${method}`);
  assert.equal(up.got.length, before);
});

test('window bounds only for windows of own targets', async (t) => {
  const { client, own, sent } = await setup(t);
  for (const method of ['Browser.getWindowBounds', 'Browser.setWindowBounds', 'Browser.setContentsSize']) refused(await client.call(method, { windowId: 7 }), `${method} before asking for the window`);
  allowed(await client.call('Browser.getWindowForTarget', { targetId: own }), 'getWindowForTarget');
  for (const method of ['Browser.getWindowBounds', 'Browser.setWindowBounds', 'Browser.setContentsSize']) {
    for (const windowId of [8, '7', undefined, null]) refused(await client.call(method, { windowId }), `${method}(${windowId})`);
    allowed(await client.call(method, { windowId: 7 }), method);
  }
});

test('everything not on the allowlist is refused, at browser level and on a session', async (t) => {
  const { client, up, session } = await setup(t);
  const never = ['Browser.close', 'Browser.crash', 'Browser.crashGpuProcess', 'Browser.getBrowserCommandLine', 'Browser.executeBrowserCommand', 'Browser.getHistograms',
    'Target.attachToBrowserTarget', 'Target.exposeDevToolsProtocol', 'Target.sendMessageToTarget', 'Target.setRemoteLocations', 'Target.openDevTools', 'Target.getDevToolsTarget',
    'SystemInfo.getProcessInfo', 'Extensions.loadUnpacked', 'PWA.install', 'Cast.enable', 'Tethering.bind', 'Autofill.trigger', 'Memory.simulatePressureNotification',
    'Foo.bar', 'constructor', '__proto__', 'toString', '', 'Target', 'Target.', 'target.getTargets', 'Page.navigate.x'];
  const before = up.got.length;
  for (const method of never) for (const s of [undefined, session]) {
    if (method === 'Page.navigate.x' && s) continue;   // an unknown method of a page domain is the page's business
    refused(await client.call(method, {}, s), `${method || '(empty)'} session=${s}`);
  }
  for (const method of ['Page.enable', 'Runtime.evaluate', 'Network.getAllCookies', 'Storage.clearDataForOrigin', 'Tracing.start', 'DOM.getDocument']) {
    refused(await client.call(method, {}), `browser-level ${method}`);
  }
  assert.equal(up.got.length, before, 'nothing refused reached the browser');
  refused(await client.call('Tracing.end', {}, session), 'Tracing.end');
  refused(await client.call('Tracing.start', {}, session), 'tracing records other contexts');
  for (const method of ['Page.enable', 'Runtime.evaluate', 'Network.getAllCookies', 'DOM.getDocument', 'Input.dispatchMouseEvent', 'Emulation.setCPUThrottlingRate']) {
    allowed(await client.call(method, {}, session), `page session ${method}`);
  }
  allowed(await client.call('Browser.getVersion'), 'Browser.getVersion');
  allowed(await client.call('Target.setDiscoverTargets', { discover: true }), 'Target.setDiscoverTargets');
});

test('URLs that reach other tabs are refused: browser-internal pages and the automation port', async (t) => {
  const { client, chrome, session, sent } = await setup(t);
  const port = chrome.port;
  const bad = ['chrome://version', 'chrome://discards', 'chrome://inspect/#pages', 'CHROME://process-internals', ' chrome://history', 'chr\nome://discards', 'chrome:discards', 'about:discards',
    'view-source:chrome://discards', 'view-source:view-source:chrome://discards', 'devtools://devtools/bundled/inspector.html', 'chrome-untrusted://print', 'chrome-extension://abc/x.html',
    `http://localhost:${port}/json/list`, `http://[::1]:${port}/json/close/abc`, `HTTP://LocalHost:${port}/`, `https://anything.example:${port}/`,
    'discards', '//chrome/discards', '', undefined, 5];
  for (const url of bad) {
    refused(await client.call('Page.navigate', { url }, session), `navigate ${JSON.stringify(url)}`);
    if (url !== undefined) refused(await client.call('Target.createTarget', { url }), `createTarget ${JSON.stringify(url)}`);
    if (url !== undefined) refused(await client.call('Network.loadNetworkResource', { url }, session), `loadNetworkResource ${JSON.stringify(url)}`);
    if (url !== undefined) refused(await client.call('Fetch.continueRequest', { requestId: '1', url }, session), `continueRequest ${JSON.stringify(url)}`);
  }
  assert.equal(sent('Page.navigate').length, 0);
  assert.equal(sent('Target.createTarget').length, 1, 'only the initial tab');
  for (const url of ['https://example.com/a?u=chrome://x', 'http://localhost:3000/', 'data:text/html,x', 'file:///C:/x.html', 'about:blank', 'about:blank#x', 'javascript:void 0', 'blob:https://example.com/1']) {
    allowed(await client.call('Page.navigate', { url }, session), `navigate ${url}`);
  }
  allowed(await client.call('Fetch.continueRequest', { requestId: '1' }, session), 'continueRequest without a new url');
});

test('page content cannot load the automation port: the proxy fails those requests browser-wide', async (t) => {
  const { chrome, client, up, session, sent } = await setup(t);
  assert.deepEqual(sent('Fetch.enable').map((m) => [m.sessionId, m.params]), [[undefined, { patterns: [{ urlPattern: `*://*:${chrome.port}/*` }] }]]);
  up.emit({ method: 'Fetch.requestPaused', params: { requestId: 'r1', request: { url: `${chrome.url}/json/list` } } });
  await until(() => sent('Fetch.failRequest').length === 1, 'the request to be failed');
  assert.deepEqual(sent('Fetch.failRequest')[0].params, { requestId: 'r1', errorReason: 'BlockedByClient' });
  assert.equal(client.events('Fetch.requestPaused').length, 0);
  up.emit({ sessionId: session, method: 'Fetch.requestPaused', params: { requestId: 'r2' } });   // the client's own interception
  await until(() => client.events('Fetch.requestPaused').length === 1, "the client's own pause");
  assert.equal(sent('Fetch.failRequest').length, 1);
  for (const method of ['Fetch.disable', 'Fetch.enable', 'Fetch.continueRequest']) refused(await client.call(method, {}), `browser-level ${method}`);
});

test('the port block goes by the port, not by text: every other request of any context is let through', async (t) => {
  const { chrome, up, sent } = await setup(t);
  const pause = (url, i) => up.emit({ method: 'Fetch.requestPaused', params: { requestId: `r${i}`, request: { url } } });
  const through = [`https://site.test/login?next=http://localhost:${chrome.port}/x`, `http://site.test/a:${chrome.port}/`];
  const blocked = [`${chrome.url}/json/list`, `ws://localhost:${chrome.port}/devtools/browser/x`, `http://[::1]:${chrome.port}/`, 'not a url'];
  [...through, ...blocked].forEach(pause);
  await until(() => sent('Fetch.continueRequest').length + sent('Fetch.failRequest').length === through.length + blocked.length, 'every pause answered');
  assert.deepEqual(sent('Fetch.continueRequest').map((m) => [m.sessionId, m.params]), through.map((_, i) => [undefined, { requestId: `r${i}` }]));
  assert.deepEqual(sent('Fetch.failRequest').map((m) => m.params.requestId), blocked.map((_, i) => `r${through.length + i}`));
});

// Chrome puts its own extension worker and UI pages into a new context too; they list and end other contexts' tabs.
const INTERNAL = ['chrome-extension://abc/worker.js', 'chrome://omnibox-popup.top-chrome/', 'chrome-untrusted://print/', 'devtools://devtools/x.html',
  'CHROME://discards/', 'view-source:chrome://version/', 'blob:chrome-extension://abc/1'];

test('browser-internal targets in the own context do not exist', async (t) => {
  const { client, up, ctx, own, session, sent } = await setup(t);
  const internal = INTERNAL.map((url, i) => ({ ...info(`int${i}`, ctx, 'service_worker'), url }));
  up.extra.push(...internal);
  assert.deepEqual((await client.call('Target.getTargets')).result.targetInfos.map((x) => x.targetId), [own]);
  const before = up.got.length;
  for (const { targetId, url } of internal) {
    up.emit({ method: 'Target.targetCreated', params: { targetInfo: up.extra.find((x) => x.targetId === targetId) } });
    for (const method of ['Target.attachToTarget', 'Target.activateTarget', 'Target.closeTarget']) refused(await client.call(method, { targetId }), `${method} ${url}`);
  }
  assert.equal(up.got.length, before, 'none of them reached the browser');
  internal.forEach((x, i) => up.emit({ method: 'Target.attachedToTarget', params: { sessionId: `I${i}`, targetInfo: x, waitingForDebugger: true } }));
  // also as a child of an own session, with or without a context id
  up.emit({ sessionId: session, method: 'Target.attachedToTarget', params: { sessionId: 'K1', targetInfo: internal[0], waitingForDebugger: true } });
  up.emit({ sessionId: session, method: 'Target.attachedToTarget', params: { sessionId: 'K2', targetInfo: { targetId: 'k2', type: 'iframe', url: INTERNAL[0] }, waitingForDebugger: true } });
  await until(() => sent('Target.detachFromTarget').length === internal.length + 2, 'every one to be detached');
  await settle();
  for (const s of ['I0', 'I1', 'K1', 'K2']) refused(await client.call('Runtime.evaluate', { expression: '1' }, s), `commands on ${s}`);
  assert.equal(client.inbox.filter((m) => m.method === 'Target.targetCreated' || m.method === 'Target.attachedToTarget').length, 0);
});

test('an own tab that turns into a browser-internal page is let go of', async (t) => {
  const { client, up, ctx, own, session, sent } = await setup(t);
  const changed = (url) => up.emit({ method: 'Target.targetInfoChanged', params: { targetInfo: { ...info(own, ctx), url } } });
  changed('chrome://settings/');
  await until(() => sent('Target.detachFromTarget').length === 1, 'the session to be detached');
  assert.deepEqual(sent('Target.detachFromTarget')[0].params, { sessionId: session });
  assert.equal(sent('Target.detachFromTarget')[0].sessionId, undefined, 'detached by the session that attached it');
  refused(await client.call('Target.attachToTarget', { targetId: own }), 'attaching to it');
  assert.equal(client.events('Target.targetInfoChanged').length, 0);
  up.emit({ method: 'Target.detachedFromTarget', params: { sessionId: session, targetId: own } });   // Chrome confirms
  await until(() => client.events('Target.detachedFromTarget').length === 1, 'the client to hear of it');
  refused(await client.call('Runtime.evaluate', { expression: '1' }, session), 'the old session');
  changed('https://example.com/');
  await until(() => client.events('Target.targetInfoChanged').length === 1, 'the tab to be back');
  allowed(await client.call('Target.attachToTarget', { targetId: own }), 'an ordinary page again');
});

test('a browser that refuses, drops or fails during session setup: the client is turned away, the proxy survives', async (t) => {
  const chrome = await fakeChrome();
  t.after(() => chrome.close());
  const { proc, ws } = await startProxy(t, chrome);
  for (const mode of ['refuse', 'drop', 'error']) {
    chrome.state.mode = mode;
    const began = Date.now();
    await assert.rejects(connect(ws), /502/, `${mode}; proxy stderr: ${proc.log}`);
    assert.ok(Date.now() - began < 5000, `${mode}: answered at once, not after a call timeout`);
    await settle();
    assert.equal(proc.exitCode, null, `${mode}: the proxy survives (stderr: ${proc.log})`);
    await until(() => chrome.conns.every((c) => c.closed), `${mode}: the upstream socket to be closed`, 5000);
  }
  chrome.state.mode = undefined;
  const again = await connect(ws);
  allowed(await again.call('Browser.getVersion'), 'a later connection works');
});

test('hostile messages: nothing but the checked fields is forwarded', async (t) => {
  const { client, up, session } = await setup(t);
  const raw = async (text, id) => {
    client.ws.send(text);
    await until(() => client.inbox.some((m) => m.id === id), `reply to ${text}`);
    return client.inbox.find((m) => m.id === id);
  };
  const before = up.got.length;
  refused(await raw('{"id":1001,"method":5}', 1001), 'non-string method');
  refused(await raw('{"id":1002}', 1002), 'no method');
  refused(await raw('{"id":1003,"method":["Browser.getVersion"]}', 1003), 'array method');
  refused(await raw('{"id":1004,"method":"Browser.getVersion","sessionId":""}', 1004), 'empty sessionId');
  refused(await raw('{"id":1005,"method":"Browser.getVersion","sessionId":null}', 1005), 'null sessionId');
  refused(await raw(`{"id":1006,"method":"Page.enable","sessionId":["${session}"]}`, 1006), 'array sessionId');
  refused(await raw('{"id":1007,"method":"Page.enable","sessionId":"__proto__"}', 1007), 'unknown sessionId');
  refused(await raw('{"id":1008,"method":"Target.closeTarget","params":"theirs"}', 1008), 'string params');
  refused(await raw('{"id":1009,"method":"Target.getTargets","method":"Browser.close"}', 1009), 'duplicate method, last one wins');
  assert.equal(up.got.length, before);

  allowed(await raw('{"id":1010,"method":"Browser.close","method":"Browser.getVersion","extra":{"method":"Browser.close"}}', 1010), 'the last method is the checked one');
  assert.ok(!up.raw.at(-1).includes('Browser.close') && !up.raw.at(-1).includes('extra'), up.raw.at(-1));
  allowed(await raw(`{"id":1011,"sessionId":"S-theirs","sessionId":"${session}","method":"Page.enable"}`, 1011), 'the last sessionId is the checked one');
  assert.ok(!up.raw.at(-1).includes('S-theirs'));
  allowed(await raw('{"id":1012,"method":"Target.getTargets","params":{"__proto__":{"browserContextId":"FOREIGN"}}}', 1012), 'getTargets');

  for (const text of ['not json', '[1]', 'null', '"Browser.close"', '{"method":"Browser.close"}', '{"id":"1","method":"Browser.close"}', '{"id":1.5,"method":"Browser.close"}']) {
    client.ws.send(text);
  }
  await settle();
  assert.equal(up.got.filter((m) => m.method === 'Browser.close').length, 0);
  allowed(await client.call('Browser.getVersion'), 'the connection survives junk');
  const ids = up.got.map((m) => m.id);
  assert.equal(new Set(ids).size, ids.length, 'client ids never collide with the proxy\'s own');
});

test('upstream errors keep the client id and grant nothing', async (t) => {
  const chrome = await fakeChrome();
  t.after(() => chrome.close());
  const { ws } = await startProxy(t, chrome);
  const client = await connect(ws);
  const up = chrome.conns[0];
  up.ws.removeAllListeners('message');
  up.ws.on('message', (d) => { const m = JSON.parse(d); up.emit({ id: m.id, error: { code: -32000, message: 'no such thing' } }); });
  assert.equal((await client.call('Target.createBrowserContext')).error.message, 'no such thing');
  assert.equal((await client.call('Target.getTargets')).error.message, 'no such thing');
});

test('SIGTERM disposes the context and ends the proxy', async (t) => {
  const { proxy, up, ctx } = await setup(t);
  proxy.proc.kill('SIGTERM');
  await once(proxy.proc, 'exit');
  assert.deepEqual(up.got.filter((m) => m.method === 'Target.disposeBrowserContext').map((m) => m.params.browserContextId), [ctx]);
  await until(() => up.closed, 'upstream closed');
});

test('a disconnecting client disposes its contexts; a lost browser drops the client', async (t) => {
  const { chrome, proxy, client, up, ctx } = await setup(t);
  const sub = (await client.call('Target.createBrowserContext')).result.browserContextId;
  client.ws.close();
  await until(() => up.closed, 'upstream closed');
  assert.deepEqual(up.got.filter((m) => m.method === 'Target.disposeBrowserContext').map((m) => m.params.browserContextId).sort(), [ctx, sub].sort());
  const again = await connect(proxy.ws);
  chrome.conns[1].ws.terminate();
  await until(() => again.ws.readyState === WebSocket.CLOSED, 'client dropped');
  assert.equal(proxy.proc.exitCode, null, 'the proxy serves a reconnect');
});

test('an unreachable browser refuses the client', async (t) => {
  const chrome = await fakeChrome();
  const { ws } = await startProxy(t, chrome);
  chrome.close();
  await assert.rejects(connect(ws));
});

test('the proxy exits when the process it was started for is gone', async (t) => {
  const chrome = await fakeChrome();
  t.after(() => chrome.close());
  const owner = spawn('sleep', ['30']);
  const { proc } = await startProxy(t, chrome, ['--owner-pid', String(owner.pid)]);
  await settle();
  assert.equal(proc.exitCode, null);
  owner.kill('SIGKILL');
  await until(() => proc.exitCode !== null, 'the proxy to exit');
});
