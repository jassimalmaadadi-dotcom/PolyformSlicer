// End-to-end relay check over real HTTP and WebSocket, the way a Mac and an
// iPad use it: enroll, route check, host and app connect, frames both ways,
// wrong and cross-route credentials refused, the owner env route still pairs,
// DELETE, then 410. Synthetic values only; prints statuses, never a secret.
//
//   Offline, local workerd (Miniflare), nothing on the network:
//     node e2e_local.mjs --miniflare <node_modules dir with miniflare> --state <empty dir>
//   Against a running relay (staging only, see docs/RELAY_ENROLL_DEPLOY_RUNBOOK.md):
//     STUDIO_E2E_APP_AUTH_V3=... STUDIO_E2E_HOST_AUTH_V3=... node e2e_local.mjs --base https://<staging host>
//   (the two variables are the staging Worker's synthetic owner-route values;
//   without them the owner-route step is skipped). Add --budget-bytes N when the
//   staging Worker has ROUTE_DAILY_BYTES = N, to check the day budget too.
// One run enrolls up to three routes (the per-IP limit is 3 an hour), retries
// the first enrollment three times (answered 200 and not counted), and deletes
// them all at the end.
//
//   Rollback rehearsal (the same --base or --miniflare/--state options):
//     --keep FILE                enroll one route, keep it, save its synthetic secrets in FILE (0600, new file)
//     --check FILE --expect N    host upgrade must answer N: 101 on this relay, 401 on the relay before it
//     --delete FILE              DELETE that route, then 410; removes FILE
//     --owner 1                  only check that the synthetic owner env route pairs (works on old and new relays)
//   With --miniflare, --worker PATH runs another worker file on the same state
//   (for example the previous relay, to rehearse a rollback locally).
import http from 'node:http';
import https from 'node:https';
import { createHash, randomBytes } from 'node:crypto';
import { pathToFileURL, fileURLToPath } from 'node:url';
import { join, dirname } from 'node:path';
import { readFileSync, writeFileSync, unlinkSync } from 'node:fs';
import { b64url, fromB64url, routeFromChallenge, leadingZeroBits } from './worker.mjs';

const V3 = 'studio-stream-auth-v3';
const args = Object.fromEntries(process.argv.slice(2).reduce((pairs, value, i, all) => (i % 2 ? pairs : [...pairs, [value.replace(/^--/, ''), all[i + 1]]]), []));
const basic = (user, secret) => 'Basic ' + Buffer.from(user + ':' + secret).toString('base64');
const hex = n => randomBytes(n).toString('hex');
const verifier = (role, secret) => createHash('sha256').update('studio-relay/3/' + role + '-secret').update(Buffer.from([0])).update(secret).digest('hex');

// ---- A minimal WebSocket client (RFC 6455) so refused upgrades show their HTTP status ----
class MiniSocket {
  constructor(socket, head) {
    this.socket = socket; this.buffer = Buffer.from(head ?? []); this.messages = []; this.waiters = []; this.closed = null;
    socket.on('data', d => { this.buffer = Buffer.concat([this.buffer, d]); this.parse(); });
    socket.on('close', () => { this.closed ??= 1006; this.wake(); });
    socket.on('error', () => {});
  }
  parse() {
    for (;;) {
      if (this.buffer.length < 2) return;
      let length = this.buffer[1] & 127, at = 2;
      if (length === 126) { if (this.buffer.length < 4) return; length = this.buffer.readUInt16BE(2); at = 4; }
      else if (length === 127) { if (this.buffer.length < 10) return; length = Number(this.buffer.readBigUInt64BE(2)); at = 10; }
      if (this.buffer.length < at + length) return;
      const op = this.buffer[0] & 15, payload = Buffer.from(this.buffer.subarray(at, at + length));
      this.buffer = this.buffer.subarray(at + length);
      if (op === 8) { this.closed = payload.length >= 2 ? payload.readUInt16BE(0) : 1005; this.write(8, payload.subarray(0, 2)); this.socket.end(); }
      else if (op === 9) this.write(10, payload);
      else if (op === 1) this.messages.push(payload.toString());
      else if (op === 2) this.messages.push(payload);
      this.wake();
    }
  }
  wake() { for (const w of this.waiters.splice(0)) w(); }
  write(op, payload) {
    if (this.socket.destroyed) return;
    const mask = randomBytes(4), n = payload.length;
    const head = n < 126 ? Buffer.from([0x80 | op, 0x80 | n]) : Buffer.from([0x80 | op, 0x80 | 126, n >> 8, n & 255]);
    this.socket.write(Buffer.concat([head, mask, Buffer.from(payload.map((b, i) => b ^ mask[i % 4]))]));
  }
  send(data) { this.write(typeof data === 'string' ? 1 : 2, Buffer.from(data)); }
  async next(ms = 5000) {
    const deadline = Date.now() + ms;
    while (!this.messages.length) {
      if (this.closed !== null) throw new Error('socket closed ' + this.closed);
      if (Date.now() > deadline) throw new Error('no message in time');
      await new Promise(resolve => { this.waiters.push(resolve); setTimeout(resolve, 100); });
    }
    return this.messages.shift();
  }
  async waitClosed(ms = 5000) {
    const deadline = Date.now() + ms;
    while (this.closed === null && Date.now() < deadline) await new Promise(resolve => { this.waiters.push(resolve); setTimeout(resolve, 100); });
    return this.closed;
  }
  close(code = 1000) { const p = Buffer.alloc(2); p.writeUInt16BE(code); this.write(8, p); }
}
function client(base) {
  const lib = new URL(base).protocol === 'https:' ? https : http;
  const request = (method, path, headers = {}, body = null) => new Promise((resolve, reject) => {
    const r = lib.request(new URL(path, base), { method, headers: body ? { ...headers, 'Content-Length': Buffer.byteLength(body) } : headers }, res => {
      const chunks = []; res.on('data', c => chunks.push(c)); res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks).toString() }));
    });
    r.on('error', reject); r.setTimeout(15000, () => r.destroy(new Error('timeout'))); r.end(body ?? undefined);
  });
  const upgrade = (path, authorization, protocol = V3) => new Promise((resolve, reject) => {
    const key = randomBytes(16).toString('base64');
    const r = lib.request(new URL(path, base), { headers: { Authorization: authorization, Connection: 'Upgrade', Upgrade: 'websocket',
      'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': key, 'Sec-WebSocket-Protocol': protocol } });
    r.on('response', res => { res.resume(); resolve({ status: res.statusCode }); });
    r.on('upgrade', (res, socket, head) => {
      const accept = createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
      if (res.headers['sec-websocket-accept'] !== accept) { socket.destroy(); reject(new Error('bad accept')); return; }
      resolve({ status: 101, protocol: res.headers['sec-websocket-protocol'], ws: new MiniSocket(socket, head) });
    });
    r.on('error', reject); r.setTimeout(15000, () => r.destroy(new Error('timeout'))); r.end();
  });
  return { request, upgrade };
}
const frame = (kind, seq, payload = []) => { const b = Buffer.alloc(5 + payload.length); b[0] = kind; b.writeUInt32BE(seq, 1); Buffer.from(payload).copy(b, 5); return b; };

// The Mac's enrollment steps (design §4.3), including the route recomputation (review F8).
async function enroll(c) {
  const challenge = await c.request('GET', '/studio/v3/enroll');
  if (challenge.status !== 200) throw new Error('challenge status ' + challenge.status + ' (is enrollment on?)');
  const body = JSON.parse(challenge.body), bytes = fromB64url(body.challenge, 48);
  const secrets = { app: hex(32), host: hex(32) }, app_verifier = verifier('app', secrets.app), host_verifier = verifier('host', secrets.host);
  const work = Buffer.alloc(16);
  for (let i = 0; ; i++) {
    work.writeUInt32BE(i, 12);
    if (leadingZeroBits(createHash('sha256').update('studio-relay/3/enroll-work').update(bytes).update(work).update(app_verifier).update(host_verifier).digest()) >= body.difficulty) break;
  }
  const posted = JSON.stringify({ app_verifier, challenge: body.challenge, client: 'companion/1.1.0', host_verifier, kind: 'studio_enroll', schema_version: 1, work: b64url(work) });
  const post = await c.request('POST', '/studio/v3/enroll', { 'Content-Type': 'application/json' }, posted);
  if (post.status !== 201) throw new Error('enroll status ' + post.status);
  const route = await routeFromChallenge(bytes), answer = JSON.parse(post.body);
  if (answer.route !== route || answer.app_username !== 'sr3a-' + route || answer.host_username !== 'sr3h-' + route) throw new Error('route mismatch');
  return { route, secrets, posted, difficulty: body.difficulty, noStore: post.headers['cache-control'] === 'no-store' };
}

function checker(results) {
  return (name, actual, expected) => { results.push({ name, ok: actual === expected, actual, expected }); if (actual !== expected) throw new Error(name + ': ' + actual + ' (expected ' + expected + ')'); };
}
export async function scenario(base, ownerAuth, budgetBytes = 0) {
  const c = client(base), results = [], check = checker(results);
  const a = await enroll(c);
  check('enroll 201, no-store', a.noStore, true);
  // The same request again (a Mac's crash retry) answers 200 with the same route
  // and is not counted: this address still enrolls the next routes below,
  // although one address may make only 3 routes an hour.
  let retried = 0;
  for (let i = 0; i < 3; i++) {
    const again = await c.request('POST', '/studio/v3/enroll', { 'Content-Type': 'application/json' }, a.posted);
    if (again.status === 200 && JSON.parse(again.body).route === a.route) retried++;
  }
  check('enroll retry x3: 200, same route, not counted', retried, 3);
  check('route check 204', (await c.request('GET', '/studio/v3/route', { Authorization: basic('sr3h-' + a.route, a.secrets.host) })).status, 204);
  const host = await c.upgrade('/studio/v3/host', basic('sr3h-' + a.route, a.secrets.host));
  check('host 101', host.status, 101);
  check('host subprotocol', host.protocol, V3);
  const app = await c.upgrade('/studio/v3/stream', basic('sr3a-' + a.route, a.secrets.app));
  check('app 101', app.status, 101);
  check('host greeting', await host.ws.next(), 'paired-auth-v3');
  app.ws.send(frame(0, 1, [1, 2, 3]));
  check('app to host frame', Buffer.compare(await host.ws.next(), frame(0, 1, [1, 2, 3])), 0);
  host.ws.send(frame(1, 1));
  check('host ack to app', Buffer.compare(await app.ws.next(), frame(1, 1)), 0);
  host.ws.send(frame(0, 1, [9]));
  check('host to app frame', Buffer.compare(await app.ws.next(), frame(0, 1, [9])), 0);
  app.ws.send(frame(1, 1));
  check('app ack to host', Buffer.compare(await host.ws.next(), frame(1, 1)), 0);
  check('wrong secret 401', (await c.upgrade('/studio/v3/host', basic('sr3h-' + a.route, hex(32)))).status, 401);
  check('role swap 401', (await c.upgrade('/studio/v3/host', basic('sr3a-' + a.route, a.secrets.app))).status, 401);
  const b = await enroll(c);
  check('cross-route 401', (await c.upgrade('/studio/v3/stream', basic('sr3a-' + b.route, a.secrets.app))).status, 401);
  if (ownerAuth) {
    const ownerHost = await c.upgrade('/studio/v3/host', ownerAuth.host), ownerApp = await c.upgrade('/studio/v3/stream', ownerAuth.app);
    check('owner env route host 101', ownerHost.status, 101);
    check('owner env route app 101', ownerApp.status, 101);
    check('owner env route greeting', await ownerHost.ws.next(), 'paired-auth-v3');
    ownerApp.ws.close(); ownerHost.ws.close();
  } else results.push({ name: 'owner env route (skipped: no synthetic owner values given)', ok: true });
  app.ws.close();
  check('peer closed', await host.ws.waitClosed(), 1001);
  const done = [a, b];
  if (budgetBytes) {
    // The day's byte budget, stored by the runtime when the client closes (needs
    // ROUTE_DAILY_BYTES = budgetBytes on the relay, at most 65531).
    const r = await enroll(c); done.push(r);
    const h = await c.upgrade('/studio/v3/host', basic('sr3h-' + r.route, r.secrets.host));
    const p = await c.upgrade('/studio/v3/stream', basic('sr3a-' + r.route, r.secrets.app));
    check('budget route pairs', (await h.ws.next()) === 'paired-auth-v3' && p.status, 101);
    p.ws.send(frame(0, 1, new Array(budgetBytes).fill(7)));
    await h.ws.next();
    p.ws.close();
    check('budget stream closed', await h.ws.waitClosed(), 1001);
    let status = 0;
    for (let i = 0; i < 20 && status !== 429; i++) {
      const next = await c.upgrade('/studio/v3/stream', basic('sr3a-' + r.route, r.secrets.app));
      status = next.status; if (next.ws) next.ws.close();
      if (status !== 429) await new Promise(resolve => setTimeout(resolve, 100));
    }
    check('app over the day budget 429', status, 429);
  }
  for (const r of done) check('delete 204', (await c.request('DELETE', '/studio/v3/route', { Authorization: basic('sr3h-' + r.route, r.secrets.host) })).status, 204);
  check('host after delete 410', (await c.upgrade('/studio/v3/host', basic('sr3h-' + a.route, a.secrets.host))).status, 410);
  check('route check after delete 410', (await c.request('GET', '/studio/v3/route', { Authorization: basic('sr3h-' + a.route, a.secrets.host) })).status, 410);
  return results;
}

async function keepRoute(base, file) {
  const c = client(base), results = [], check = checker(results), r = await enroll(c);
  const host = await c.upgrade('/studio/v3/host', basic('sr3h-' + r.route, r.secrets.host));
  check('kept route: host 101', host.status, 101);
  host.ws.close();
  writeFileSync(file, JSON.stringify({ route: r.route, app: r.secrets.app, host: r.secrets.host }), { mode: 0o600, flag: 'wx' });
  return results;
}
async function checkRoute(base, file, expect) {
  const saved = JSON.parse(readFileSync(file, 'utf8')), c = client(base), results = [], check = checker(results);
  const host = await c.upgrade('/studio/v3/host', basic('sr3h-' + saved.route, saved.host));
  check('kept route: host ' + expect, host.status, expect);
  if (host.status === 101) {
    const app = await c.upgrade('/studio/v3/stream', basic('sr3a-' + saved.route, saved.app));
    check('kept route: app 101', app.status, 101);
    check('kept route: greeting', await host.ws.next(), 'paired-auth-v3');
    app.ws.close(); host.ws.close();
  }
  return results;
}
async function deleteRoute(base, file) {
  const saved = JSON.parse(readFileSync(file, 'utf8')), c = client(base), results = [], check = checker(results);
  check('kept route: delete 204', (await c.request('DELETE', '/studio/v3/route', { Authorization: basic('sr3h-' + saved.route, saved.host) })).status, 204);
  check('kept route: host after delete 410', (await c.upgrade('/studio/v3/host', basic('sr3h-' + saved.route, saved.host))).status, 410);
  unlinkSync(file);
  return results;
}

async function ownerRoute(base, ownerAuth) {
  if (!ownerAuth) throw new Error('--owner needs the synthetic owner-route values');
  const c = client(base), results = [], check = checker(results);
  const host = await c.upgrade('/studio/v3/host', ownerAuth.host), app = await c.upgrade('/studio/v3/stream', ownerAuth.app);
  check('owner env route host 101', host.status, 101);
  check('owner env route app 101', app.status, 101);
  check('owner env route greeting', await host.ws.next(), 'paired-auth-v3');
  app.ws.close(); host.ws.close();
  return results;
}

async function main() {
  let base = args.base, mf = null, ownerAuth = null, budgetBytes = Number(args['budget-bytes'] ?? 0);
  if (args.miniflare) {
    if (!args.state) throw new Error('--state <empty dir> is required with --miniflare');
    const { Miniflare, convertV4MiniflareOptions } = await import(pathToFileURL(join(args.miniflare, 'miniflare/dist/src/index.js')));
    // Synthetic owner-route values, made fresh for this run only.
    ownerAuth = { app: basic('studio-app-' + hex(8), hex(32)), host: basic('studio-host-' + hex(8), hex(32)) };
    budgetBytes = 64;
    const scriptPath = args.worker ?? fileURLToPath(new URL('./worker.mjs', import.meta.url));
    const options = {
      // Module names are relative to modulesRoot; a script outside it would get a "../" name workerd refuses.
      modules: true, scriptPath, modulesRoot: dirname(scriptPath), compatibilityDate: '2026-09-18',
      durableObjects: { RELAY: { className: 'StudioRelay', useSQLite: true } },
      bindings: { ENROLL_ENABLED: 'true', ENROLL_KEY: hex(32), ENROLL_DIFFICULTY: '16', ROUTE_DAILY_BYTES: String(budgetBytes),
                  APP_AUTH: basic('synthetic-legacy-app', hex(32)), HOST_AUTH: basic('synthetic-legacy-host', hex(32)),
                  APP_AUTH_V3: ownerAuth.app, HOST_AUTH_V3: ownerAuth.host },
      host: '127.0.0.1', port: 0, cf: false, enableDevRegistry: false, telemetry: { enabled: false },
      resourcePersistencePath: join(args.state, 'persist'), resourceTmpPath: join(args.state, 'tmp'),
    };
    // Miniflare 5 takes a `workers` list; it ships a converter for the flat v4 shape.
    mf = new Miniflare(convertV4MiniflareOptions ? convertV4MiniflareOptions(options) : options);
    base = (await mf.ready).href;
  } else if (base) {
    if (process.env.STUDIO_E2E_APP_AUTH_V3 && process.env.STUDIO_E2E_HOST_AUTH_V3)
      ownerAuth = { app: process.env.STUDIO_E2E_APP_AUTH_V3, host: process.env.STUDIO_E2E_HOST_AUTH_V3 };
  } else throw new Error('give --miniflare <dir> --state <dir>, or --base <url>');
  try {
    const results = args.keep ? await keepRoute(base, args.keep)
                  : args.check ? await checkRoute(base, args.check, Number(args.expect))
                  : args.delete ? await deleteRoute(base, args.delete)
                  : args.owner ? await ownerRoute(base, ownerAuth)
                  : await scenario(base, ownerAuth, budgetBytes);
    for (const r of results) console.log((r.ok ? 'ok   ' : 'FAIL ') + r.name);
    console.log(JSON.stringify({ e2e: 'passed', checks: results.length, runtime: mf ? 'local workerd (miniflare)' : 'remote' }));
  } finally { if (mf) await mf.dispose(); }
}
if (import.meta.url === pathToFileURL(process.argv[1]).href) main().catch(e => { console.error('e2e failed: ' + e.message); process.exit(1); });
