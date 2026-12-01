// Local end to end through the stand-in runtime in worker_pipe.mjs (a child
// process, as the Swift/Python pipe tests use it): enroll, admit, pipe frames,
// refuse, delete. Offline; synthetic values only.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';
import { fromB64url, b64url } from './worker.mjs';
import { solveWork, nodeVerifier, basic, frame, secrets } from './worker_testkit.mjs';
const V3 = 'studio-stream-auth-v3';
const owner = { APP_AUTH: basic('synthetic-legacy-app', 'a'.repeat(64)), HOST_AUTH: basic('synthetic-legacy-host', 'b'.repeat(64)),
                APP_AUTH_V3: basic('studio-app-0001', 'c'.repeat(64)), HOST_AUTH_V3: basic('studio-host-0001', 'd'.repeat(64)) };

function pipe() {
  const child = spawn(process.execPath, [fileURLToPath(new URL('./worker_pipe.mjs', import.meta.url))], { stdio: ['pipe', 'pipe', 'inherit'] });
  const waiting = new Map(), events = [];
  let id = 0;
  readline.createInterface({ input: child.stdout }).on('line', line => {
    const message = JSON.parse(line);
    if (message.event) events.push(message);
    else { const done = waiting.get(message.id); waiting.delete(message.id); done(message); }
  });
  const call = q => new Promise(resolve => { const n = ++id; waiting.set(n, resolve); child.stdin.write(JSON.stringify({ id: n, ...q }) + '\n'); })
    .then(m => { if (m.error) throw new Error(m.error); return m.result; });
  const frameText = (kind, seq) => Buffer.from(frame(kind, seq)).toString('base64');
  return { call, events, frameText, end: () => new Promise(resolve => { child.on('exit', resolve); child.stdin.end(); }) };
}
async function enrollThroughPipe(p, ip) {
  const challenge = await p.call({ op: 'request', path: '/studio/v3/enroll', headers: { 'CF-Connecting-IP': ip } });
  assert.equal(challenge.status, 200);
  const body = JSON.parse(challenge.body), s = secrets();
  const app_verifier = nodeVerifier('app', s.app), host_verifier = nodeVerifier('host', s.host);
  const work = b64url(solveWork(fromB64url(body.challenge, 48), app_verifier, host_verifier, body.difficulty));
  const request = { app_verifier, challenge: body.challenge, client: 'companion/1.1.0', host_verifier, kind: 'studio_enroll', schema_version: 1, work };
  const response = await p.call({ op: 'request', method: 'POST', path: '/studio/v3/enroll', body: JSON.stringify(request),
                                  headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': ip } });
  return { response, s, route: response.status === 201 ? JSON.parse(response.body).route : null };
}

test('pipe owner mode is unchanged: init, open, frame, close on one StudioRelay', async () => {
  const p = pipe();
  try {
    assert.deepEqual(await p.call({ op: 'init', env: owner }), { ready: true });
    assert.deepEqual(await p.call({ op: 'open', name: 'h', path: '/studio/v3/host', authorization: owner.HOST_AUTH_V3, protocol: V3 }), { status: 101, protocol: V3 });
    assert.deepEqual(await p.call({ op: 'open', name: 'a', path: '/studio/v3/stream', authorization: owner.APP_AUTH_V3, protocol: V3 }), { status: 101, protocol: V3 });
    assert.deepEqual(await p.call({ op: 'frame', name: 'a', frame: p.frameText(0, 1) }), { accepted: true });
    assert.deepEqual(await p.call({ op: 'close', name: 'a' }), { closed: true });
    assert.deepEqual(p.events.map(e => [e.event, e.name, e.text ?? e.code ?? 'frame']),
      [['delivery', 'h', 'paired-auth-v3'], ['delivery', 'h', 'frame'], ['closed', 'h', 1001], ['closed', 'a', 1000]]);
  } finally { await p.end(); }
});

test('local end to end: enroll, admit host and app, pipe both ways, refuse wrong and cross-route credentials, owner route still pairs, delete', async () => {
  const p = pipe();
  try {
    assert.deepEqual(await p.call({ op: 'init', worker: true, env: { ...owner, ENROLL_ENABLED: 'true', ENROLL_KEY: 'k'.repeat(64), ENROLL_DIFFICULTY: '16' } }),
                     { ready: true, worker: true });
    const { response, s, route } = await enrollThroughPipe(p, '192.0.2.50');
    assert.equal(response.status, 201);
    assert.equal(response.headers['cache-control'], 'no-store');
    const host = 'sr3h-' + route, app = 'sr3a-' + route;
    assert.deepEqual(await p.call({ op: 'request', path: '/studio/v3/route', headers: { Authorization: basic(host, s.host) } }),
                     { status: 204, headers: { 'cache-control': 'no-store' }, body: null });
    assert.deepEqual(await p.call({ op: 'open', name: 'h', path: '/studio/v3/host', authorization: basic(host, s.host), protocol: V3 }), { status: 101, protocol: V3 });
    await p.call({ op: 'hibernate' });
    assert.deepEqual(await p.call({ op: 'open', name: 'a', path: '/studio/v3/stream', authorization: basic(app, s.app), protocol: V3 }), { status: 101, protocol: V3 });
    for (const [from, kind, seq] of [['a', 0, 1], ['h', 1, 1], ['h', 0, 1], ['a', 1, 1], ['a', 0, 2]])
      assert.deepEqual(await p.call({ op: 'frame', name: from, frame: p.frameText(kind, seq) }), { accepted: true });
    const deliveries = p.events.filter(e => e.event === 'delivery').map(e => [e.name, e.text ?? Buffer.from(e.frame, 'base64')[0]]);
    assert.deepEqual(deliveries, [['h', 'paired-auth-v3'], ['h', 0], ['a', 1], ['a', 0], ['h', 1], ['h', 0]]);
    // Wrong secret, a role swap and another route's credential are refused.
    assert.equal((await p.call({ op: 'open', name: 'x', path: '/studio/v3/host', authorization: basic(host, '0'.repeat(64)), protocol: V3 })).status, 401);
    assert.equal((await p.call({ op: 'open', name: 'x', path: '/studio/v3/host', authorization: basic(app, s.app), protocol: V3 })).status, 401);
    const other = await enrollThroughPipe(p, '192.0.2.51');
    assert.equal(other.response.status, 201);
    assert.equal((await p.call({ op: 'open', name: 'x', path: '/studio/v3/stream', authorization: basic('sr3a-' + other.route, s.app), protocol: V3 })).status, 401);
    // The owner's env route still pairs next to the per-route ones.
    assert.equal((await p.call({ op: 'open', name: 'oh', path: '/studio/v3/host', authorization: owner.HOST_AUTH_V3, protocol: V3 })).status, 101);
    assert.equal((await p.call({ op: 'open', name: 'oa', path: '/studio/v3/stream', authorization: owner.APP_AUTH_V3, protocol: V3 })).status, 101);
    assert.ok(p.events.some(e => e.event === 'delivery' && e.name === 'oh' && e.text === 'paired-auth-v3'));
    // Close, then delete the route: its sockets close and it answers 410 from then on.
    assert.deepEqual(await p.call({ op: 'close', name: 'a' }), { closed: true });
    assert.equal((await p.call({ op: 'request', method: 'DELETE', path: '/studio/v3/route', headers: { Authorization: basic(host, s.host) } })).status, 204);
    assert.equal((await p.call({ op: 'open', name: 'h2', path: '/studio/v3/host', authorization: basic(host, s.host), protocol: V3 })).status, 410);
    assert.equal((await p.call({ op: 'request', path: '/studio/v3/route', headers: { Authorization: basic(host, s.host) } })).status, 410);
    const { points } = await p.call({ op: 'points' });
    assert.deepEqual(points.filter(x => x.event === 'stream_closed').map(x => [x.bytes, x.messages]), [[12, 3], [6, 2]]);
    assert.ok(points.some(x => x.event === 'admit_410') && points.some(x => x.event === 'route_deleted'));
    assert.ok(!JSON.stringify(points).includes('192.0.2'));
  } finally { await p.end(); }
});

test('pipe worker mode: enrollment is off without the secrets', async () => {
  const p = pipe();
  try {
    await p.call({ op: 'init', worker: true, env: owner });
    const off = await p.call({ op: 'request', path: '/studio/v3/enroll' });
    assert.equal(off.status, 503); assert.equal(off.headers['retry-after'], '900');
  } finally { await p.end(); }
});
