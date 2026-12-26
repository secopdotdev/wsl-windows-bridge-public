// Live: the real chrome-devtools-mcp through `--isolated`, and the proxy's refusals, on a throwaway Windows Chrome.
// Run only through tests/test-devtools-isolation-live.sh, which starts that Chrome and passes its endpoint.
import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import WebSocket from 'ws';

const { LIVE_CDP: CDP, LIVE_BROWSER_PATH: BROWSER_PATH, LIVE_WRAPPER: WRAPPER, LIVE_PROXY: PROXY } = process.env;
assert.ok(CDP && BROWSER_PATH && WRAPPER && PROXY, 'run this through tests/test-devtools-isolation-live.sh');
const cdpPort = new URL(CDP).port;
const nonce = randomBytes(4).toString('hex');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const until = async (cond, what, ms = 20000) => {
  for (const end = Date.now() + ms; !(await cond());) {
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await sleep(100);
  }
};
const children = new Set();
let origin, server, browser, hits = 0;

// A raw CDP connection; call() resolves with the whole reply, ok() with the result.
async function cdp(url) {
  const ws = new WebSocket(url, { perMessageDeflate: false });
  const pending = new Map();
  let id = 0;
  ws.on('message', (d) => { const m = JSON.parse(d); pending.get(m.id)?.(m); });
  await once(ws, 'open');
  const call = (method, params, sessionId) => new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`${method} timed out`)), 20000);
    pending.set(++id, (m) => { clearTimeout(timer); resolve(m); });
    ws.send(JSON.stringify({ id, method, params, sessionId }));
  });
  const ok = async (method, params, sessionId) => {
    const m = await call(method, params, sessionId);
    assert.ok(!m.error, `${method}: ${m.error?.message}`);
    return m.result;
  };
  const evaluate = async (expression, sessionId) =>
    (await ok('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }, sessionId)).result.value;
  return { ws, call, ok, evaluate };
}

before(async () => {
  server = createServer((req, res) => {
    if (req.url === '/cached') { hits++; res.writeHead(200, { 'cache-control': 'max-age=3600' }); return res.end('x'); }
    if (req.url === '/to-port') return res.writeHead(302, { location: `${CDP}/json/list`, 'access-control-allow-origin': '*' }).end();
    res.writeHead(200, { 'content-type': 'text/html' }).end(`<!doctype html><title>${req.url}</title><button>b</button>`);
  });
  server.listen(0, [127, 0, 0, 1].join('.'));
  await once(server, 'listening');
  origin = `http://localhost:${server.address().port}`;

  // Guard before anything destructive: this must be the fresh Chrome the harness started, not somebody's browser.
  assert.notEqual(cdpPort, '19222');
  const version = await (await fetch(`${CDP}/json/version`)).json();
  assert.equal(new URL(version.webSocketDebuggerUrl).pathname, BROWSER_PATH, "the endpoint is the harness's own Chrome");
  const tabs = (await (await fetch(`${CDP}/json/list`)).json()).filter((t) => t.type === 'page');
  assert.ok(tabs.every((t) => t.url === 'about:blank' || t.url.startsWith('chrome://new')), `a fresh browser, got ${tabs.map((t) => t.url)}`);
  browser = await cdp(version.webSocketDebuggerUrl);
});

after(() => {
  for (const child of children) child.kill('SIGTERM');
  browser?.ws.terminate();
  server.closeAllConnections();
  server.close();
});

// A tab in the DEFAULT context: the signed-in state and open pages that an isolated session must not reach.
async function userTab(path) {
  const { targetId } = await browser.ok('Target.createTarget', { url: `${origin}${path}` });
  const { sessionId } = await browser.ok('Target.attachToTarget', { targetId, flatten: true });
  await until(async () => (await browser.evaluate('document.title', sessionId)) === path, `the tab ${path}`);
  const { targetInfo } = await browser.ok('Target.getTargetInfo', { targetId });
  return { targetId, sessionId, contextId: targetInfo.browserContextId };
}
const privateContexts = async () => (await browser.ok('Target.getBrowserContexts')).browserContextIds.length;

// ---- the MCP server, over stdio, through the wrapper -------------------------------------------------------------------
async function mcp(...flags) {
  const p = spawn(WRAPPER, flags, { stdio: ['pipe', 'pipe', 'pipe'] });
  children.add(p);
  p.log = '';
  p.stderr.on('data', (d) => { p.log += d; });
  const pending = new Map();
  let buf = '', id = 0;
  p.stdout.on('data', (d) => {
    buf += d;
    for (let i; (i = buf.indexOf('\n')) >= 0; buf = buf.slice(i + 1)) {
      const m = JSON.parse(buf.slice(0, i));
      pending.get(m.id)?.(m);
    }
  });
  const rpc = (method, params) => new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`${method} timed out; stderr: ${p.log.slice(-1500)}`)), 45000);
    pending.set(++id, (m) => { clearTimeout(timer); resolve(m); });
    p.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
  });
  await rpc('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'live', version: '0' } });
  p.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' })}\n`);
  const tool = async (name, args = {}) => {
    const r = await rpc('tools/call', { name, arguments: args });
    return { failed: !!(r.error || r.result.isError), text: r.error?.message ?? r.result.content.map((c) => c.text ?? c.type).join('\n') };
  };
  const ok = async (name, args) => {
    const r = await tool(name, args);
    assert.ok(!r.failed, `${name} ${JSON.stringify(args)}: ${r.text}`);
    return r.text;
  };
  // list_pages -> Map(pageId -> url)
  const pages = async () => new Map([...(await ok('list_pages')).matchAll(/^(\d+): (\S+)/gm)].map((m) => [Number(m[1]), m[2]]));
  const stop = async () => {
    if (p.exitCode !== null) return;
    p.kill('SIGTERM');
    await once(p, 'exit');
    children.delete(p);
  };
  return { proc: p, tool, ok, pages, stop };
}
const href = (server, pageId) => server.tool('evaluate_script', { pageId, function: '() => location.href' });

test('--isolated: session A cannot list, select or script session B\'s tab, or the default context\'s', async () => {
  const user = await userTab(`/user-${nonce}`);
  await browser.ok('Storage.setCookies', { cookies: [{ name: 'victim_default', value: '1', url: origin }] });
  const a = await mcp('--isolated');
  const b = await mcp('--isolated');
  await b.ok('new_page', { url: `${origin}/b-${nonce}` });
  await a.ok('new_page', { url: `${origin}/a-${nonce}` });

  for (const [session, mine, theirs] of [[a, 'a', 'b'], [b, 'b', 'a']]) {
    const listed = await session.pages();
    const urls = [...listed.values()].join(' ');
    assert.ok(urls.includes(`/${mine}-${nonce}`), urls);
    assert.ok(!urls.includes(`/${theirs}-${nonce}`) && !urls.includes(`/user-${nonce}`), urls);
    // Every id the server might know, listed or not: none leads anywhere but to an own tab.
    for (let pageId = 1; pageId <= 12; pageId++) {   // (0 means "the selected page" to the server)
      const select = await session.tool('select_page', { pageId });
      assert.equal(!select.failed, listed.has(pageId), `session ${mine} select_page ${pageId}: ${select.text.slice(0, 200)}`);
      const where = await href(session, pageId);
      assert.ok(!where.text.includes(`/${theirs}-${nonce}`) && !where.text.includes(`/user-${nonce}`), where.text);
      assert.equal(!where.failed, listed.has(pageId), `session ${mine} evaluate_script ${pageId}: ${where.text.slice(0, 200)}`);
    }
  }
  // Logged out: the default context's cookie is not the session's.
  const [aPage] = [...(await a.pages())].find(([, url]) => url.includes('/a-'));
  const cookie = await a.ok('evaluate_script', { pageId: aPage, function: '() => "cookie=[" + document.cookie + "]"' });
  assert.ok(cookie.includes('cookie=[]'), cookie);
  assert.equal(await privateContexts(), 2);

  await a.stop();
  await until(async () => (await privateContexts()) === 1, "A's context to be disposed");
  assert.ok([...(await b.pages()).values()].join(' ').includes(`/b-${nonce}`), 'B is untouched by A ending');
  await b.stop();
  await until(async () => (await privateContexts()) === 0, "B's context to be disposed");
  await browser.ok('Target.closeTarget', { targetId: user.targetId });
});

test('negative control: without --isolated, session A lists, selects and scripts session B\'s tab', async () => {
  const a = await mcp();
  const b = await mcp();
  await b.ok('new_page', { url: `${origin}/control-b-${nonce}` });
  const found = [...(await a.pages())].find(([, url]) => url.includes(`/control-b-${nonce}`));
  assert.ok(found, "A lists B's tab");
  await a.ok('select_page', { pageId: found[0] });
  assert.ok((await href(a, found[0])).text.includes(`/control-b-${nonce}`), "A runs script in B's tab");
  await b.ok('close_page', { pageId: [...(await b.pages())].find(([, url]) => url.includes('/control-b-'))[0] });
  await a.stop();
  await b.stop();
});

test('--isolated: ordinary tools work; a performance trace is refused', async (t) => {
  const a = await mcp('--isolated');
  await a.ok('new_page', { url: `${origin}/tools-${nonce}` });
  const [pageId] = [...(await a.pages())].find(([, url]) => url.includes('/tools-'));
  await a.ok('take_snapshot', { pageId });
  await a.ok('take_screenshot', { pageId });
  await a.ok('list_console_messages', { pageId });
  await a.ok('list_network_requests', { pageId });
  const trace = await a.tool('performance_start_trace', { pageId, reload: false, autoStop: true });
  t.diagnostic(`performance_start_trace failed=${trace.failed}: ${trace.text.slice(0, 300)}`);
  assert.ok(trace.failed && /refused Tracing/.test(trace.text), trace.text);
  const audit = await a.tool('lighthouse_audit', { pageId, mode: 'navigation' });
  assert.ok(!audit.failed && audit.text.includes('Accessibility'), audit.text.slice(0, 600));
  const refusals = [...new Set(a.proc.log.split('\n').filter((l) => l.startsWith('cdp-context-proxy:')))];
  t.diagnostic(`proxy refusals: ${refusals.join(' | ') || 'none'}`);
  await a.stop();
});

// ---- raw CDP through the proxy: the refusals, and what the allowed destructive commands reach -------------------------
test('refusals on a page session, and allowed clearing commands stay inside the session\'s context', async (t) => {
  const proxy = spawn(process.execPath, [PROXY, CDP], { stdio: ['ignore', 'pipe', 'inherit'] });
  children.add(proxy);
  const endpoint = String((await once(proxy.stdout, 'data'))[0]).trim();

  const user = await userTab(`/raw-user-${nonce}`);
  async function own(label) {
    const c = await cdp(endpoint);
    const [{ targetId }] = (await c.ok('Target.getTargets')).targetInfos.filter((x) => x.type === 'page');
    const { sessionId } = await c.ok('Target.attachToTarget', { targetId, flatten: true });
    await c.ok('Page.navigate', { url: `${origin}/raw-${label}` }, sessionId);
    await until(async () => (await c.evaluate('document.title', sessionId)) === `/raw-${label}`, `tab ${label}`);
    const contextId = (await browser.ok('Target.getTargetInfo', { targetId })).targetInfo.browserContextId;
    return { ...c, targetId, sessionId, contextId };
  }
  const a = await own('a');
  const b = await own('b');
  assert.equal(new Set([user.contextId, a.contextId, b.contextId]).size, 3);

  const seed = (label) => `(async () => {
    document.cookie = 'victim_${label}=1; max-age=3600; path=/';
    localStorage.setItem('k', '${label}');
    await new Promise((res, rej) => { const r = indexedDB.open('db'); r.onsuccess = () => { r.result.close(); res(); }; r.onerror = rej; });
    await (await fetch('/cached')).text();
  })()`;
  const tabs = { default: (e) => browser.evaluate(e, user.sessionId), a: (e) => a.evaluate(e, a.sessionId), b: (e) => b.evaluate(e, b.sessionId) };
  const state = async (label) => JSON.parse(await tabs[label](`(async () => JSON.stringify({
    cookies: document.cookie.split('; ').filter(Boolean).sort(), local: localStorage.getItem('k'),
    databases: (await indexedDB.databases()).map((d) => d.name) }))()`));
  const seeded = (label) => ({ cookies: [`victim_${label}=1`], local: label, databases: ['db'] });
  const reseed = async () => {
    for (const [label, run] of Object.entries(tabs)) await run(seed(label));
  };
  const othersIntact = async (after) => {
    assert.deepEqual(await state('default'), seeded('default'), `default context after ${after}`);
    assert.deepEqual(await state('b'), seeded('b'), `session B after ${after}`);
  };
  await reseed();

  const onPage = [
    ...['Storage.getCookies', 'Storage.setCookies', 'Storage.clearCookies'].flatMap((m) => [
      [m, {}], [m, { browserContextId: a.contextId }], [m, { browserContextId: b.contextId }], [m, { browserContextId: user.contextId }],
    ]),
    ['Storage.clearDataForStorageKey', { storageKey: `${origin}/`, storageTypes: 'all' }],
    ['Storage.clearTrustTokens', { issuerOrigin: origin }],
    ['Storage.runBounceTrackingMitigations', {}],
    ['Tracing.start', {}],
    ['Browser.close', {}],
    ['Page.navigate', { url: `${CDP}/json/list` }],
  ];
  const onBrowser = [
    ...[b.contextId, user.contextId].flatMap((browserContextId) => [
      ['Storage.getCookies', { browserContextId }], ['Storage.clearCookies', { browserContextId }],
    ]),
    ...[b.targetId, user.targetId].flatMap((targetId) => ['Target.attachToTarget', 'Target.activateTarget', 'Target.closeTarget'].map((m) => [m, { targetId }])),
    ['Target.disposeBrowserContext', { browserContextId: b.contextId }],
    ['Browser.close', {}],
  ];
  for (const [cases, sessionId] of [[onPage, a.sessionId], [onBrowser, undefined]]) {
    for (const [method, params] of cases) {
      const reply = await a.call(method, params, sessionId);
      assert.match(reply.error?.message ?? '', /cdp-context-proxy refused/, `${method} ${JSON.stringify(params)} ${sessionId ? 'on a page session' : 'at browser level'}`);
    }
  }
  t.diagnostic(`refused live: ${onPage.length} commands on a page session, ${onBrowser.length} at browser level`);
  await othersIntact('the refused commands');
  assert.deepEqual(await state('a'), seeded('a'));

  // Allowed commands that delete: each must reach session A's data only.
  const cookie = (label) => ({ name: `victim_${label}`, url: origin });
  const clearing = [
    ['Network.clearBrowserCookies', {}],
    ...['default', 'b', 'a'].map((l) => ['Network.deleteCookies', cookie(l)]),
    ['Network.setCookie', { name: 'planted', value: '1', url: origin }],
    ['Network.setCookies', { cookies: [{ name: 'planted2', value: '1', url: origin }] }],
    ['DOMStorage.clear', { storageId: { securityOrigin: origin, isLocalStorage: true } }],
    ['IndexedDB.deleteDatabase', { securityOrigin: origin, databaseName: 'db' }],
    ['Storage.clearDataForOrigin', { origin, storageTypes: 'all' }],
    ['Network.clearBrowserCache', {}],
  ];
  for (const [method, params] of clearing) {
    await reseed();
    const before = hits;
    await a.ok(method, params, a.sessionId);
    await othersIntact(`${method} ${JSON.stringify(params)}`);
    if (method === 'Network.clearBrowserCache') {
      await tabs.default("fetch('/cached').then((r) => r.text())");
      await tabs.b("fetch('/cached').then((r) => r.text())");
      assert.equal(hits, before, "default's and B's HTTP cache survive A's clearBrowserCache");
    }
  }
  await reseed();
  await a.ok('Storage.clearDataForOrigin', { origin, storageTypes: 'all' }, a.sessionId);
  assert.deepEqual(await state('a'), { cookies: [], local: null, databases: [] }, "clearDataForOrigin did clear A's own data");
  await othersIntact('clearDataForOrigin');
  await a.ok('Storage.getUsageAndQuota', { origin }, a.sessionId);

  // Chrome puts its extension worker and UI pages in a new context too; the session must not see them.
  const internal = (x) => /^(chrome|chrome-extension|chrome-untrusted|devtools):/.test(x.url);
  const seen = (await a.ok('Target.getTargets', { filter: [{}] })).targetInfos;
  assert.deepEqual(seen.filter(internal), [], 'no browser-internal target');
  const hidden = (await browser.ok('Target.getTargets', { filter: [{}] })).targetInfos.filter((x) => x.browserContextId === a.contextId && internal(x));
  t.diagnostic(`browser-internal targets Chrome has in the session's context: ${hidden.map((x) => `${x.type} ${x.url}`).join(', ') || 'none'}`);
  for (const { targetId, url } of hidden) {
    assert.match((await a.call('Target.attachToTarget', { targetId, flatten: true })).error?.message ?? '', /cdp-context-proxy refused/, url);
  }

  // The port block is for the port: another context may still open a URL that only contains it.
  assert.equal(await browser.evaluate(`fetch('${origin}/q?next=${CDP}/x').then(() => 'loaded', () => 'blocked')`, user.sessionId), 'loaded');

  // A redirect from Network.loadNetworkResource passes the proxy's block; Chrome's own response check is what hides the port.
  const frameId = (await a.ok('Page.getFrameTree', {}, a.sessionId)).frameTree.frame.id;
  const load = async (path) => (await a.ok('Network.loadNetworkResource', { frameId, url: `${origin}${path}`, options: { disableCache: true, includeCredentials: false } }, a.sessionId)).resource;
  assert.equal((await load('/cached')).success, true, 'the method itself works (lighthouse needs it)');
  const redirected = await load('/to-port');
  assert.ok(!redirected.success && !redirected.stream, `the port was read through a redirect: ${JSON.stringify(redirected)}`);

  // A page's own script cannot read the automation port either.
  const port = `${CDP}/json/list`;
  assert.equal(await a.evaluate(`fetch('${port}', { mode: 'no-cors' }).then(() => 'reached', () => 'blocked')`, a.sessionId), 'blocked');
  await a.evaluate(`location.href = '${port}'; 1`, a.sessionId);
  await sleep(1000);
  const body = await a.evaluate('document.body?.innerText ?? ""', a.sessionId);
  assert.ok(!body.includes('webSocketDebuggerUrl'), body.slice(0, 200));

  // Negative control for the cookie refusal: straight to Chrome, the same command from a private context's page wipes DEFAULT.
  await reseed();
  const { browserContextId } = await browser.ok('Target.createBrowserContext');
  const { targetId } = await browser.ok('Target.createTarget', { url: `${origin}/raw-c`, browserContextId });
  const { sessionId } = await browser.ok('Target.attachToTarget', { targetId, flatten: true });
  await browser.ok('Storage.clearCookies', {}, sessionId);
  assert.deepEqual((await state('default')).cookies, [], 'without the proxy the default context loses its cookies');
  await browser.ok('Target.disposeBrowserContext', { browserContextId });

  a.ws.close();
  b.ws.close();
  proxy.kill('SIGTERM');
  await once(proxy, 'exit');
  children.delete(proxy);
});
