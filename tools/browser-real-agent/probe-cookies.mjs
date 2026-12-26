// Test helper: spawn an MCP server command, list tools, read cookie NAMES for example.com via browser_run_code_unsafe, optionally linger.
// Usage: node probe-cookies.mjs <command> [args...]   env HOLD_MS lingers before exit. Prints one JSON line.
import { spawn } from 'node:child_process';
const [cmd, ...args] = process.argv.slice(2);
const p = spawn(cmd, args, { stdio: ['pipe', 'pipe', 'inherit'] });
let buf = '', id = 0; const waits = new Map();
p.stdout.on('data', (d) => { buf += d; let i; while ((i = buf.indexOf('\n')) >= 0) { const l = buf.slice(0, i); buf = buf.slice(i + 1); try { const m = JSON.parse(l); waits.get(m.id)?.(m); } catch {} } });
const rpc = (method, params) => new Promise((res, rej) => { const n = ++id; const t = setTimeout(() => rej(new Error('timeout ' + method)), 60000); waits.set(n, (m) => { clearTimeout(t); res(m); }); p.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: n, method, params }) + '\n'); });
p.on('exit', (c) => { if (!done) { console.log(JSON.stringify({ error: 'server exited', code: c })); process.exit(1); } });
let done = false;
try {
  await rpc('initialize', { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'probe', version: '1' } });
  p.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n');
  const tools = (await rpc('tools/list', {})).result.tools.map((t) => t.name);
  const code = `async (page) => JSON.stringify((await page.context().cookies()).filter(x => /example\\.com$/.test(x.domain)).map(x => x.name))`;
  const r = await rpc('tools/call', { name: 'browser_run_code_unsafe', arguments: { code } });
  const text = (r.result?.content ?? []).map((c) => c.text).join('\n');
  const names = (text.match(/\[[^\]]*\]/) ?? ['[]'])[0].replace(/\\"/g, '"');
  console.log(JSON.stringify({ tools: tools.length, cookies: names }));
  if (process.env.HOLD_MS) await new Promise((r) => setTimeout(r, Number(process.env.HOLD_MS)));
} catch (e) { console.log(JSON.stringify({ error: String(e) })); }
done = true; p.kill('SIGTERM'); process.exit(0);
