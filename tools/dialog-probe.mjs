// Probe: does a JS dialog opened by a page stay handleable via @playwright/mcp for N seconds?
//   node dialog-probe.mjs <http-cdp-url> iso|def <delay-seconds> [npx-pkg]   -> prints "<mode> <N>s handle: OK(empty)" or the error text
// Used by tests/test-dialog-persistence.sh (regression for the watcher auto-dismissing dialogs).
import { spawn } from "node:child_process";
const [url, iso, delay, pkg] = process.argv.slice(2);
const p = spawn("npx",["-y",pkg||"@playwright/mcp@0.0.83","--cdp-endpoint",url,...(iso==="iso"?["--isolated"]:[])],{stdio:["pipe","pipe","ignore"]});
let buf="";const pend=new Map();let id=0;
p.stdout.on("data",d=>{buf+=d;let i;while((i=buf.indexOf("\n"))>=0){const l=buf.slice(0,i);buf=buf.slice(i+1);try{const m=JSON.parse(l);pend.get(m.id)?.(m)}catch{}}});
const rpc=(method,params)=>new Promise(r=>{const i=++id;pend.set(i,r);p.stdin.write(JSON.stringify({jsonrpc:"2.0",id:i,method,params})+"\n")});
const call=async(name,args)=>{const r=await rpc("tools/call",{name,arguments:args});return (r.result?.content||[]).map(c=>c.text).join(" ").replace(/\s+/g," ").slice(0,200)+(r.result?.isError?" [ERR]":"")};
await rpc("initialize",{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"x",version:"0"}});
p.stdin.write(JSON.stringify({jsonrpc:"2.0",method:"notifications/initialized"})+"\n");
await call("browser_navigate",{url:"data:text/html,<button id=a onclick=\"alert('hi')\">A</button>"});
console.log("click:",(await call("browser_click",{target:"#a"})).match(/Modal state[^#]*/)?.[0]||"no modal");
await new Promise(r=>setTimeout(r,Number(delay)*1000));
console.log(iso,delay+"s handle:",await call("browser_handle_dialog",{accept:true})||"OK(empty)");
await call("browser_close",{}); p.kill();
