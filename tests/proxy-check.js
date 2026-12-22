// Runs a proxy binary (Delphi or Go) against a local stub server.
// Usage: node tests/proxy-check.js <path to mxMCPProxy[.exe]>
// The binary is copied to a temp folder, so its real INI and log stay untouched.
const http = require('http'), net = require('net'), fs = require('fs'),
  os = require('os'), path = require('path'), { spawn } = require('child_process');

const src = process.argv[2];
if (!src || !fs.existsSync(src)) { console.error('usage: node proxy-check.js <proxy binary>'); process.exit(2); }

const sleep = ms => new Promise(r => setTimeout(r, ms));
const INIT = { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 'check', version: '1' } } };
const LIST = { jsonrpc: '2.0', id: 2, method: 'tools/list', params: {} };
const CALL = { jsonrpc: '2.0', id: 3, method: 'tools/call', params: { name: 'mx_create_doc', arguments: {} } };

function stub(handle) {
  const seen = [], count = {};
  const srv = http.createServer((q, r) => {
    let b = ''; q.on('data', d => b += d); q.on('end', () => {
      const j = JSON.parse(b), m = j.method;
      count[m] = (count[m] || 0) + 1;
      seen.push([m, (j.params && j.params.protocolVersion) || '', q.headers['mcp-protocol-version'] ?? '-'].join('|'));
      const send = (c, o) => { r.writeHead(c, { 'Content-Type': 'application/json' }); r.end(o ? JSON.stringify(o) : ''); };
      if (handle && handle({ m, n: count[m], q, r, send, j })) return;
      if (m === 'initialize') return send(200, { jsonrpc: '2.0', id: j.id, result: { protocolVersion: j.params.protocolVersion } });
      if (j.id === undefined) return send(202);
      send(200, { jsonrpc: '2.0', id: j.id, result: {} });
    });
  });
  return { srv, seen };
}
const listen = (srv, port = 0) => new Promise(r => srv.listen(port, '127.0.0.1', () => r(srv.address().port)));

// together=true writes all lines in ONE write, as a client may do.
async function proxy(url, lines, waitMs, extra = '', together = false) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mxproxy-'));
  const exe = path.join(dir, path.basename(src));
  fs.copyFileSync(src, exe);
  const ini = path.join(dir, 't.ini');
  fs.writeFileSync(ini, `[Server]\r\nUrl=${url}\r\nApiKey=test\r\n${extra}[Agent]\r\nPolling=0\r\n`);
  const p = spawn(exe, [ini], { cwd: dir });
  let out = ''; p.stdout.on('data', d => out += d); p.stderr.resume();
  const exited = new Promise(r => p.on('exit', r));
  const got = () => out.split('\n').filter(x => x.trim()).length;
  const end = Date.now() + waitMs;
  if (together) {
    // 'nonl': the last line has no line feed (the pipe closes after it)
    p.stdin.write(lines.map((l, i) => JSON.stringify(l) + (together === 'nonl' && i === lines.length - 1 ? '' : '\n')).join(''));
    while (got() < lines.length && Date.now() < end) await sleep(50);
  }
  for (let i = 0; !together && i < lines.length; i++) {
    p.stdin.write(JSON.stringify(lines[i]) + '\n');
    while (got() <= i && Date.now() < end) await sleep(50);
  }
  p.stdin.end();
  const timer = setTimeout(() => p.kill(), 3000);
  await exited; clearTimeout(timer);
  const log = fs.readFileSync(path.join(dir, 'mxMCPProxy.log'), 'utf8');
  fs.rmSync(dir, { recursive: true, force: true });
  return { out: out.split('\n').filter(x => x.trim()), log, pid: p.pid };
}

const results = [];
const check = (name, ok, info) => results.push([ok, name, ok ? '' : JSON.stringify(info)]);
const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b);

async function withStub(handle, lines, waitMs) {
  const s = stub(handle), port = await listen(s.srv);
  const r = await proxy(`http://127.0.0.1:${port}/mcp`, lines, waitMs);
  s.srv.closeAllConnections(); s.srv.close();
  return { ...r, seen: s.seen };
}

const PING = { jsonrpc: '2.0', id: 4, method: 'ping' };

const tests = [
  async () => { // several requests arriving in one pipe read
    const s = stub(null), port = await listen(s.srv);
    const r = await proxy(`http://127.0.0.1:${port}/mcp`, [INIT, LIST, PING, PING, PING, PING], 8000, '', true);
    s.srv.closeAllConnections(); s.srv.close();
    check('six requests in one write are all answered', r.out.length === 6, { answered: r.out.length, seen: s.seen.length });
  },
  async () => { // the last request has no line feed and the pipe closes after it
    const s = stub(null), port = await listen(s.srv);
    const r = await proxy(`http://127.0.0.1:${port}/mcp`, [PING, { ...PING, id: 6 }], 8000, '', 'nonl');
    s.srv.closeAllConnections(); s.srv.close();
    check('last line without line feed is answered', r.out.length === 2, { answered: r.out.length });
  },
  async () => { // one line longer than the 4096-byte read block, plus a short one after it
    const big = { jsonrpc: '2.0', id: 5, method: 'ping', params: { pad: 'x'.repeat(9000) } };
    const s = stub(null), port = await listen(s.srv);
    const r = await proxy(`http://127.0.0.1:${port}/mcp`, [big, PING], 8000, '', true);
    s.srv.closeAllConnections(); s.srv.close();
    check('line over 4096 bytes and the line after it are both answered', r.out.length === 2, { answered: r.out.length });
  },
  async () => {
    const r = await withStub(null, [INIT, LIST], 8000);
    check('negotiated version is sent after initialize', eq(r.seen, ['initialize|2025-11-25|-', 'tools/list||2025-11-25']), r.seen);
    check('log line has date and process id', new RegExp(`^\\d{4}-\\d\\d-\\d\\d \\d\\d:\\d\\d:\\d\\d\\.\\d{3} \\[${r.pid}\\] `).test(r.log), r.log.slice(0, 80));
  },
  async () => {
    const r = await withStub(null, [LIST], 8000);
    check('no header without negotiation', eq(r.seen, ['tools/list||-']), r.seen);
  },
  async () => {
    const r = await withStub(({ m, n, send, j }) => {
      if (m === 'initialize' && n === 2) return send(200, { jsonrpc: '2.0', id: j.id, result: { protocolVersion: '2025-06-18' } }), true;
      if (m === 'tools/list' && n === 1) return send(400, { error: 'x' }), true;
    }, [INIT, LIST], 8000);
    check('HTTP 400: re-initialize, then the new version', eq(r.seen, ['initialize|2025-11-25|-', 'tools/list||2025-11-25',
      'initialize|2025-11-25|-', 'notifications/initialized||2025-06-18', 'tools/list||2025-06-18']), r.seen);
  },
  async () => {
    const r = await withStub(({ m, send }) => m === 'tools/list' && (send(400, { error: 'x' }), true), [LIST], 8000);
    check('permanent HTTP 400: one retry, no loop', r.seen.length === 4 && r.seen[1] === 'initialize|2024-11-05|-' && /HTTP 400/.test(r.out[0]), r);
  },
  async () => {
    const r = await withStub(({ q }) => (q.socket.destroy(), true), [CALL], 8000);
    check('tools/call is not repeated after a lost connection', r.seen.length === 1 && /may have been executed/.test(r.out[0]), r);
  },
  async () => {
    const r = await withStub(({ q, r: res }) => {
      res.writeHead(200, { 'Content-Type': 'application/json', 'Content-Length': 500 });
      res.write('{"jsonrpc":"2.0","id":3,"res'); setTimeout(() => q.socket.end(), 200); return true;
    }, [CALL], 8000);
    check('cut off response is an error, not repeated', r.seen.length === 1 && r.out.length === 1 && /may have been executed/.test(r.out[0]), r);
  },
  async () => {
    const r = await withStub(({ n, q }) => n === 1 && (q.socket.destroy(), true), [LIST], 8000);
    check('tools/list is repeated once after a lost connection', r.seen.length === 2 && /"result"/.test(r.out[0]), r);
  },
  async () => { // server restart: port closed, then back
    const probe = net.createServer(), port = await listen(probe); probe.close();
    const s = stub(null); setTimeout(() => s.srv.listen(port, '127.0.0.1'), 6000);
    const r = await proxy(`http://127.0.0.1:${port}/mcp`, [CALL], 20000);
    s.srv.closeAllConnections(); s.srv.close();
    check('tools/call survives a restart, sent exactly once', s.seen.length === 1 && /"result"/.test(r.out[0] || ''), { seen: s.seen, r });
  },
  async () => { // 10.255.255.1 drops packets: the connection itself times out
    const r = await proxy('http://10.255.255.1:8080/mcp', [INIT], 45000, 'ConnectionTimeout=2000\r\n');
    check('connect timeout counts as not sent, gives up after 20s', /unreachable/.test(r.out[0] || '') && /retrying for up to 20s/.test(r.log), r);
  },
];

Promise.all(tests.map(t => t().catch(e => check('test crashed', false, e.stack)))).then(() => {
  for (const [ok, n, info] of results) console.log((ok ? 'PASS ' : 'FAIL ') + n + (info ? '\n     ' + info.slice(0, 900) : ''));
  const bad = results.filter(r => !r[0]).length;
  console.log(`${results.length - bad} PASS / ${bad} FAIL`);
  process.exit(bad ? 1 : 0);
});
