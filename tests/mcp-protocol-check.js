// Protocol acceptance check for a running mxLore server (MCP 2025-11-25).
//   MXLORE_KEY=<key> node tests/mcp-protocol-check.js [url] [--allowed-origin=<origin>]
// Default url: http://localhost:8080/mcp
// With --allowed-origin the setting connect.allowed_origins must be filled and
// contain that origin; without it the setting must be empty.
// Only read tools are called. The key is never printed.
'use strict';
const args = process.argv.slice(2);
const url = args.find(a => !a.startsWith('--')) || 'http://localhost:8080/mcp';
const originArg = args.find(a => a.startsWith('--allowed-origin='));
const allowed = originArg ? originArg.split('=').slice(1).join('=') : '';
const key = process.env.MXLORE_KEY || '';
if (!key) { console.error('MXLORE_KEY is not set'); process.exit(2); }

let pass = 0, fail = 0;
function check(name, ok, got) {
  if (ok) { pass++; console.log('PASS ' + name); }
  else { fail++; console.log('FAIL ' + name + '  got: ' + JSON.stringify(got).slice(0, 200)); }
}
function rpc(method, params, headers) {
  return post(JSON.stringify({ jsonrpc: '2.0', id: 7, method, params }), headers);
}
async function post(body, headers) {
  const res = await fetch(url, {
    method: 'POST',
    headers: Object.assign({
      'Content-Type': 'application/json',
      'Accept': 'application/json, text/event-stream',
      'Authorization': 'Bearer ' + key
    }, headers || {}),
    body
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch (e) { /* plain body */ }
  return { status: res.status, json, text };
}
const init = v => rpc('initialize', Object.assign(
  { capabilities: {}, clientInfo: { name: 'mcp-protocol-check', version: '1' } },
  v === undefined ? {} : { protocolVersion: v }));
const version = r => r.json && r.json.result && r.json.result.protocolVersion;
const LATEST = '2025-11-25';

(async () => {
  for (const v of [LATEST, '2025-06-18', '2024-11-05']) {
    const r = await init(v);
    check('AC1 initialize ' + v, version(r) === v, version(r));
  }
  for (const v of ['2025-03-26', '1.0.0', undefined, 5]) {
    const r = await init(v);
    check('AC2 initialize ' + v + ' -> latest', version(r) === LATEST, version(r));
  }

  const H = 'MCP-Protocol-Version';
  let r = await rpc('tools/list', {}, { [H]: LATEST });
  check('AC3 supported header -> 200', r.status === 200, r.status);
  r = await rpc('tools/list', {}, { [H]: '1999-01-01' });
  check('AC3 unsupported header -> 400', r.status === 400, r.status);
  const list = await rpc('tools/list', {});
  check('AC3 no header -> 200', list.status === 200, list.status);
  r = await rpc('server/discover', {}, { [H]: '2026-07-28' });
  check('AC3b discover probe -> 400 without JSON-RPC error',
    r.status === 400 && !(r.json && r.json.error && r.json.error.code !== undefined),
    { status: r.status, body: r.text });

  r = await rpc('ping');
  check('AC4 ping -> {}', !!r.json && r.json.id === 7 &&
    JSON.stringify(r.json.result) === '{}', r.json);

  r = await rpc('tools/call', { name: 'mx_detail', arguments: { doc_id: 2147483647 } });
  check('AC5 tool failure -> isError', !!r.json && !!r.json.result &&
    r.json.result.isError === true && /"status":"error"/.test(r.json.result.content[0].text), r.json);
  r = await rpc('tools/call', { name: 'mx_ping', arguments: {} });
  const okText = r.json && r.json.result ? r.json.result.content[0].text : '';
  check('AC5 success -> no isError', !!okText && r.json.result.isError !== true, r.json);
  check('AC8 mx_ping reports the latest version',
    okText.includes('"protocol":"' + LATEST + '"'), okText);
  for (const c of ['abc', 5, {}, null]) {
    r = await rpc('tools/call', { name: 'mx_ping', arguments: { compact: c } });
    check('Req6 compact=' + JSON.stringify(c) + ' is tolerated',
      !!r.json && !!r.json.result && !r.json.error, r.json);
  }
  r = await rpc('tools/call', { name: 'mx_does_not_exist', arguments: {} });
  check('AC6 unknown tool -> -32602',
    !!r.json && !!r.json.error && r.json.error.code === -32602, r.json);

  // JSON-RPC 2.0, 5.1: broken JSON is a parse error, valid JSON that is no
  // request object is an invalid request.
  const code = x => x.json && x.json.error && x.json.error.code;
  r = await post('{"jsonrpc":');
  check('Broken JSON -> -32700', code(r) === -32700, r.text);
  r = await post('[]');
  check('Empty array -> -32600', code(r) === -32600, r.text);

  const tools = (list.json && list.json.result && list.json.result.tools) || [];
  const HINTS = ['readOnlyHint', 'destructiveHint', 'idempotentHint', 'openWorldHint'];
  const missing = tools.filter(t => !t.annotations ||
    HINTS.some(h => typeof t.annotations[h] !== 'boolean')).map(t => t.name);
  check('Annotations complete on all ' + tools.length + ' tools',
    tools.length > 0 && missing.length === 0, missing);

  const foreign = { Origin: 'https://not-allowed.example' };
  const whoami = new URL('/api/whoami', url).href;
  if (allowed) {
    r = await rpc('ping', undefined, foreign);
    check('AC7 foreign origin -> 403', r.status === 403, r.status);
    r = await rpc('ping', undefined, { Origin: allowed });
    check('AC7 allowed origin -> 200', r.status === 200, r.status);
    r = await rpc('ping');
    check('AC7 no origin -> 200', r.status === 200, r.status);
    const inbox = await fetch(url + '?agent_ack=0', {
      headers: Object.assign({ Authorization: 'Bearer ' + key }, foreign) });
    check('AC7 GET agent_ack with foreign origin -> 403', inbox.status === 403, inbox.status);
    const who = await fetch(whoami, {
      headers: Object.assign({ Authorization: 'Bearer ' + key }, foreign) });
    check('AC7 GET whoami with foreign origin -> 403', who.status === 403, who.status);
  } else {
    r = await rpc('ping', undefined, foreign);
    check('AC7b empty list: foreign origin is processed', r.status === 200, r.status);
  }

  console.log('\n' + pass + ' passed, ' + fail + ' failed');
  process.exitCode = fail ? 1 : 0;
})().catch(e => { console.error('ERROR ' + e.message); process.exitCode = 2; });
