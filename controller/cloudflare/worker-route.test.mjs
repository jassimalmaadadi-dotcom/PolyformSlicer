import test from 'node:test';
import assert from 'node:assert/strict';
import worker, { StudioRelay, routeHash, utcDay } from './worker.mjs';
import { installGlobals, makeEnv, enroll, connect, deliver, hangUp, frame, basic, routeRequest, streamRequest,
         withClock, standInSocket } from './worker_testkit.mjs';
installGlobals();
const T0 = Date.UTC(2026, 10, 14, 12, 0, 0);
const DAY = 86_400_000;
const V3 = 'studio-stream-auth-v3';
const owner = { APP_AUTH: basic('synthetic-legacy-app', 'a'.repeat(64)), HOST_AUTH: basic('synthetic-legacy-host', 'b'.repeat(64)),
                APP_AUTH_V3: basic('studio-app-0001', 'c'.repeat(64)), HOST_AUTH_V3: basic('studio-host-0001', 'd'.repeat(64)) };
const events = env => env.USAGE.points.map(p => p.blobs[0]);
async function routeEnv(extra = {}) {
  const env = makeEnv(extra);
  const { body, s } = await enroll(env);
  env.RELAY.names.length = 0;
  return { env, route: body.route, s, object: env.RELAY.objects.get('route:' + body.route) };
}
const fakeRoute = 'abcdefghijklmnopqrstuvwxya';   // valid shape, never enrolled
const hex64 = c => c.repeat(64);

test('a per-route host and app pair, relay frames both ways and keep the v3 window', async () => withClock(T0, async () => {
  const { env, route, s, object } = await routeEnv();
  const host = await connect(env, 'host', route, s.host);
  assert.equal(host.response.status, 101);
  assert.equal(host.response.headers.get('Sec-WebSocket-Protocol'), V3);
  const app = await connect(env, 'app', route, s.app);
  assert.equal(app.response.status, 101);
  assert.deepEqual(host.socket.received, ['paired-auth-v3']);
  assert.equal(app.socket.meta.peer, host.socket.meta.id);
  assert.equal(app.socket.meta.window, 8); assert.equal(app.socket.meta.route, route);
  for (let i = 1; i <= 8; i++) await deliver(app.socket, frame(0, i));
  assert.equal(host.socket.received.length, 9);
  await deliver(app.socket, frame(0, 9));
  assert.equal(app.socket.closed, true, 'the window still holds in route mode');
  assert.equal(app.socket.code, 1008);
  assert.deepEqual(env.RELAY.names, ['route:' + route, 'route:' + route]);
  assert.ok(object.sockets.includes(host.socket) && object.sockets.includes(app.socket));
}));

test('wrong secret 401; role letter must match the path; unknown route 410 and writes nothing; storage error 503', async () => withClock(T0, async () => {
  const { env, route, s, object } = await routeEnv();
  const before = object.storage.writes().length;
  assert.equal((await connect(env, 'host', route, hex64('0'))).response.status, 401);
  assert.equal((await connect(env, 'app', route, s.host)).response.status, 401, 'host secret as app');
  assert.equal(object.storage.writes().length, before, 'a refused credential writes nothing');
  env.RELAY.names.length = 0;
  // Role swap: an app username on /host, a host username on /stream. Refused in the Worker.
  for (const [path, user, secret] of [['host', 'sr3a-' + route, s.app], ['stream', 'sr3h-' + route, s.host]]) {
    const r = await worker.fetch(new Request('https://relay.example/studio/v3/' + path,
      { headers: { Authorization: basic(user, secret), Upgrade: 'websocket', 'Sec-WebSocket-Protocol': V3 } }), env);
    assert.equal(r.status, 401, path);
  }
  assert.deepEqual(env.RELAY.names, [], 'role swap never reaches a Durable Object');
  for (const role of ['host', 'app']) {
    const r = await connect(env, role, fakeRoute, hex64('e'));
    assert.equal(r.response.status, 410, role);
  }
  assert.equal((await worker.fetch(routeRequest('GET', fakeRoute, hex64('e')), env)).status, 410);
  const unknown = env.RELAY.objects.get('route:' + fakeRoute);
  assert.equal(unknown.storage.data.size, 0); assert.deepEqual(unknown.storage.writes(), []);
  assert.equal(unknown.storage.alarm, null);
  object.storage.failing = true; env.RELAY.hibernate();
  assert.equal((await connect(env, 'host', route, s.host)).response.status, 503, 'never 410 on a storage error');
  assert.equal((await worker.fetch(routeRequest('GET', route, s.host), env)).status, 503);
  assert.ok(events(env).includes('admit_401') && events(env).includes('admit_410'));
}));

test('GET /studio/v3/route: 204, 401, 410, and only the host credential without Upgrade', async () => withClock(T0, async () => {
  const { env, route, s } = await routeEnv();
  const ok = await worker.fetch(routeRequest('GET', route, s.host), env);
  assert.equal(ok.status, 204); assert.equal(ok.headers.get('Cache-Control'), 'no-store');
  assert.equal((await worker.fetch(routeRequest('GET', route, hex64('1')), env)).status, 401);
  env.RELAY.names.length = 0;
  assert.equal((await worker.fetch(routeRequest('GET', route, s.app, {}, 'a'), env)).status, 401, 'app credential');
  assert.equal((await worker.fetch(routeRequest('GET', route, s.host, { Upgrade: 'websocket' }), env)).status, 400);
  assert.equal((await worker.fetch(routeRequest('GET', route, s.host, { Origin: 'https://evil.example' }), env)).status, 403);
  assert.equal((await worker.fetch(routeRequest('POST', route, s.host), env)).status, 405);
  assert.equal((await worker.fetch(routeRequest('GET', route, s.host.slice(1)), env)).status, 401);
  assert.equal((await worker.fetch(new Request('https://relay.example/studio/v3/route?x=1', { headers: { Authorization: basic('sr3h-' + route, s.host) } }), env)).status, 404);
  assert.equal((await worker.fetch(new Request('https://relay.example/studio/v3/route', { headers: { Authorization: owner.HOST_AUTH_V3 } }), env)).status, 401);
  assert.deepEqual(env.RELAY.names, [], 'none of these reached a Durable Object');
}));

test('cheap stateless checks refuse before any Durable Object', async () => withClock(T0, async () => {
  const { env, route, s } = await routeEnv();
  const base = { Authorization: basic('sr3h-' + route, s.host), Upgrade: 'websocket', 'Sec-WebSocket-Protocol': V3 };
  const cases = [
    [new Request('https://relay.example/studio/v3/host', { method: 'POST', headers: base }), 404],
    [new Request('https://relay.example/studio/v3/host?x=1', { headers: base }), 404],
    [new Request('https://relay.example/studio/v3/host', { headers: { ...base, Origin: 'https://evil.example' } }), 403],
    [new Request('https://relay.example/studio/v3/host', { headers: { ...base, Upgrade: 'h2c' } }), 403],
    [new Request('https://relay.example/studio/v3/host', { headers: { Authorization: base.Authorization, 'Sec-WebSocket-Protocol': V3 } }), 403],
    [new Request('https://relay.example/studio/v3/host', { headers: { ...base, 'Sec-WebSocket-Protocol': 'studio-stream-v2' } }), 403],
    [new Request('https://relay.example/studio/v3/host', { headers: { ...base, 'Sec-WebSocket-Protocol': V3 + ', studio-stream-v2' } }), 403],
    [streamRequest('host', 'sr3h-' + route, s.host.slice(0, 63)), 401],
    [streamRequest('host', 'sr3h-' + route, s.host.toUpperCase()), 401],
    [streamRequest('host', 'sr3h-' + route, s.host + '0'), 401],
    [streamRequest('host', 'sr3h-' + route, ''), 401],
  ];
  for (const [request, status] of cases) assert.equal((await worker.fetch(request, env)).status, status);
  assert.deepEqual(env.RELAY.names, []);
}));

test('BLOCKED_ROUTES (hash prefixes) refuses that route everywhere before any object; others are unaffected', async () => withClock(T0, async () => {
  const { env, route, s } = await routeEnv();
  const other = await enroll(env, { ip: '192.0.2.99' });
  env.BLOCKED_ROUTES = ' 0123456789abcdef,\n' + (await routeHash(route)).toUpperCase() + '  ffffffffffffffff ';
  env.RELAY.names.length = 0;
  assert.equal((await connect(env, 'host', route, s.host)).response.status, 403);
  assert.equal((await connect(env, 'app', route, s.app)).response.status, 403);
  assert.equal((await worker.fetch(routeRequest('GET', route, s.host), env)).status, 403);
  assert.equal((await worker.fetch(routeRequest('DELETE', route, s.host), env)).status, 403);
  assert.deepEqual(env.RELAY.names, []);
  assert.equal((await connect(env, 'host', other.body.route, other.s.host)).response.status, 101);
  assert.ok(events(env).includes('route_blocked'));
  env.BLOCKED_ROUTES = '';
  assert.equal((await connect(env, 'host', route, s.host)).response.status, 101, 'unblocked without a deploy');
}));

test('routes are isolated: other credentials, other objects, an object that holds another route', async () => withClock(T0, async () => {
  const { env, route, s } = await routeEnv();
  const b = await enroll(env, { ip: '192.0.2.98' });
  assert.equal((await connect(env, 'host', route, s.host)).response.status, 101);
  assert.equal((await connect(env, 'app', b.body.route, s.app)).response.status, 401, "route A's secret on route B");
  const app = await connect(env, 'app', b.body.route, b.s.app);
  assert.equal(app.response.status, 503, "route B's app never pairs with route A's idle host");
  // Even if an object held another route's record, it admits nobody.
  const record = structuredClone(env.RELAY.objects.get('route:' + route).storage.data.get('route'));
  const stray = env.RELAY.state('route:' + fakeRoute);
  stray.storage.data.set('route', record);
  assert.equal((await connect(env, 'host', fakeRoute, s.host)).response.status, 401);
}));

test('eight hosts per route; another route still has its own eight', async () => withClock(T0, async () => {
  const { env, route, s } = await routeEnv();
  for (let i = 0; i < 8; i++) assert.equal((await connect(env, 'host', route, s.host)).response.status, 101);
  assert.equal((await connect(env, 'host', route, s.host)).response.status, 503);
  const b = await enroll(env, { ip: '192.0.2.97' });
  assert.equal((await connect(env, 'host', b.body.route, b.s.host)).response.status, 101);
}));

test('idle expiry: last host time written at most daily, alarm 400 days later deletes the route, then 410', async () => withClock(T0, async clock => {
  const { env, route, s, object } = await routeEnv();
  assert.equal(object.storage.alarm, null);
  const first = await connect(env, 'host', route, s.host);
  assert.equal(object.storage.data.get('route').last_host_ms, T0);
  assert.equal(object.storage.alarm, T0 + 400 * DAY);
  const puts = object.storage.ops.filter(op => op === 'put').length;
  clock.advance(DAY - 1);
  await connect(env, 'host', route, s.host);
  assert.equal(object.storage.ops.filter(op => op === 'put').length, puts, 'no write within a day');
  clock.advance(1);
  await connect(env, 'host', route, s.host);
  assert.equal(object.storage.data.get('route').last_host_ms, T0 + DAY);
  assert.equal(object.storage.alarm, T0 + DAY + 400 * DAY);
  // An early alarm re-arms instead of deleting.
  object.storage.alarm = T0 + 2 * DAY; clock.advance(DAY);
  await env.RELAY.runAlarms(clock.now);
  assert.equal(object.storage.alarm, T0 + DAY + 400 * DAY); assert.ok(object.storage.data.has('route'));
  clock.advance(400 * DAY);
  env.RELAY.hibernate();
  await env.RELAY.runAlarms(clock.now);
  assert.equal(object.storage.data.size, 0, 'the idle route was deleted');
  assert.equal(first.socket.closed, true);
  assert.equal((await connect(env, 'host', route, s.host)).response.status, 410);
  assert.ok(events(env).includes('route_expired'));
}));

test('a never-used route is kept: no alarm, nothing deleted', async () => withClock(T0, async clock => {
  const { env, object } = await routeEnv();
  clock.advance(800 * DAY);
  await env.RELAY.runAlarms(clock.now);
  assert.ok(object.storage.data.has('route'));
}));

test('DELETE /studio/v3/route wipes the route and closes its sockets; then 410', async () => withClock(T0, async () => {
  const { env, route, s, object } = await routeEnv();
  const host = await connect(env, 'host', route, s.host), app = await connect(env, 'app', route, s.app);
  await deliver(app.socket, frame(0, 1));
  const r = await worker.fetch(routeRequest('DELETE', route, s.host), env);
  assert.equal(r.status, 204);
  assert.equal(host.socket.closed, true); assert.equal(app.socket.closed, true);
  assert.equal(object.storage.data.size, 0); assert.equal(object.storage.alarm, null);
  await hangUp(app.socket);
  assert.equal(object.storage.data.size, 0, 'a late close does not bring back a usage row');
  assert.equal((await connect(env, 'host', route, s.host)).response.status, 410);
  assert.equal((await worker.fetch(routeRequest('GET', route, s.host), env)).status, 410);
  assert.ok(events(env).includes('route_deleted'));
}));

test('daily byte budget: stored total plus live attachments, survives hibernation, refuses new apps with 429', async () => withClock(T0, async () => {
  const { env, route, s, object } = await routeEnv({ ROUTE_DAILY_BYTES: '1000' });
  const host = await connect(env, 'host', route, s.host), app = await connect(env, 'app', route, s.app);
  for (let i = 1; i <= 4; i++) { await deliver(app.socket, frame(0, i, new Array(100).fill(1))); await deliver(host.socket, frame(1, i)); }
  assert.equal(app.socket.meta.bytes, 420);
  env.RELAY.hibernate();                       // memory gone; attachments stay
  await connect(env, 'host', route, s.host);
  object.storage.data.set('usage:' + utcDay(T0), { bytes: 580, messages: 0 });
  env.RELAY.hibernate();
  const refused = await connect(env, 'app', route, s.app);
  assert.equal(refused.response.status, 429, '580 stored + 420 live reaches 1000');
  assert.equal(refused.response.headers.get('Retry-After'), String(12 * 3600));
  assert.ok(events(env).includes('budget_refused'));
  object.storage.data.set('usage:' + utcDay(T0), { bytes: 579, messages: 0 });
  assert.equal((await connect(env, 'app', route, s.app)).response.status, 101, 'one byte under');
}));

test('daily message budget: checked every 256 frames, open streams retired with 1008 even after hibernation', async () => withClock(T0, async () => {
  const { env, route, s, object } = await routeEnv({ ROUTE_DAILY_MESSAGES: '300' });
  const host = await connect(env, 'host', route, s.host), app = await connect(env, 'app', route, s.app);
  for (let i = 1; i <= 200; i++) { await deliver(app.socket, frame(0, i)); await deliver(host.socket, frame(1, i)); }
  assert.equal(app.socket.closed, false, 'no check before the 256th frame');
  env.RELAY.hibernate();
  for (let i = 201; i <= 255; i++) { await deliver(app.socket, frame(0, i)); await deliver(host.socket, frame(1, i)); }
  assert.equal(app.socket.closed, false);
  await deliver(app.socket, frame(0, 256));
  assert.equal(app.socket.closed, true); assert.equal(app.socket.code, 1008);
  assert.equal(host.socket.code, 1008);
  const usage = object.storage.data.get('usage:' + utcDay(T0));
  assert.equal(usage.messages, 256 + 255, 'both sockets settled once');
  assert.equal(usage.bytes, 256 * 6);
  await hangUp(app.socket); await hangUp(host.socket);
  assert.deepEqual(object.storage.data.get('usage:' + utcDay(T0)), usage, 'not counted twice');
  assert.equal((await connect(env, 'app', route, s.app)).response.status, 429);
  assert.ok(events(env).includes('budget_retired'));
}));

test('default budget is 50 GiB and 4 million messages a day', async () => withClock(T0, async () => {
  const { env, route, s, object } = await routeEnv();
  await connect(env, 'host', route, s.host);
  const key = 'usage:' + utcDay(T0);
  for (const [usage, status] of [[{ bytes: 50 * 1024 ** 3 - 1, messages: 0 }, 101], [{ bytes: 50 * 1024 ** 3, messages: 0 }, 429],
                                 [{ bytes: 0, messages: 3_999_999 }, 101], [{ bytes: 0, messages: 4_000_000 }, 429]]) {
    await connect(env, 'host', route, s.host);
    object.storage.data.set(key, usage);
    assert.equal((await connect(env, 'app', route, s.app)).response.status, status, JSON.stringify(usage));
  }
}));

test('usage is written on close only when something was relayed, once per socket; old days are pruned', async () => withClock(T0, async clock => {
  const { env, route, s, object } = await routeEnv();
  const idle = await connect(env, 'host', route, s.host);
  const puts = () => object.storage.ops.filter(op => op === 'put').length;
  const before = puts();
  await hangUp(idle.socket);
  assert.equal(puts(), before, 'an idle carrier closing writes nothing');
  for (const day of [-5, -3, -2, -1]) object.storage.data.set('usage:' + utcDay(T0 + day * DAY), { bytes: 1, messages: 1 });
  const host = await connect(env, 'host', route, s.host), app = await connect(env, 'app', route, s.app);
  await deliver(app.socket, frame(0, 1, [1, 2, 3])); await deliver(host.socket, frame(1, 1));
  await hangUp(app.socket);
  assert.deepEqual(object.storage.data.get('usage:' + utcDay(T0)), { bytes: 8, messages: 2 });
  assert.deepEqual([...object.storage.data.keys()].filter(k => k.startsWith('usage:')).sort(),
    ['usage:' + utcDay(T0 - 2 * DAY), 'usage:' + utcDay(T0 - DAY), 'usage:' + utcDay(T0)], 'older than 2 days pruned');
  const closed = env.USAGE.points.filter(p => p.blobs[0] === 'stream_closed');
  assert.equal(closed.length, 2);
  assert.ok(closed.every(p => p.blobs[1] === closed[0].blobs[1] && /^[0-9a-f]{16}$/.test(p.blobs[1])));
  assert.deepEqual(closed.map(p => p.doubles), [[8, 1], [0, 1]]);
  // Storage keeps verifiers and usage totals only.
  const stored = JSON.stringify([...object.storage.data]);
  for (const secret of [s.app, s.host]) assert.ok(!stored.includes(secret));
  clock.advance(DAY);
  const h2 = await connect(env, 'host', route, s.host), a2 = await connect(env, 'app', route, s.app);
  await deliver(a2.socket, frame(0, 1)); await hangUp(h2.socket);
  assert.ok(object.storage.data.has('usage:' + utcDay(T0 + DAY)));
}));

test('owner-shaped usernames always take the env path; per-route usernames go to their route object', async () => withClock(T0, async () => {
  const env = makeEnv(owner);
  const names = env.RELAY.names;
  for (const [role, auth] of [['app', owner.APP_AUTH_V3], ['host', owner.HOST_AUTH_V3]]) {
    const r = await worker.fetch(new Request('https://relay.example/studio/v3/' + (role === 'app' ? 'stream' : 'host'),
      { headers: { Authorization: auth, Upgrade: 'websocket', 'Sec-WebSocket-Protocol': V3 } }), env);
    assert.ok(r.status === 101 || r.status === 503, String(r.status));
  }
  for (const auth of [owner.APP_AUTH, owner.HOST_AUTH]) {
    await worker.fetch(new Request('https://relay.example/studio/v1/' + (auth === owner.APP_AUTH ? 'stream' : 'host'),
      { headers: { Authorization: auth, Upgrade: 'websocket', 'Sec-WebSocket-Protocol': 'studio-stream-v1' } }), env);
  }
  // Wrong owner secrets, look-alike usernames and junk never reach a route object.
  for (const user of ['studio-host-0001', 'sr3h-' + fakeRoute.toUpperCase(), 'sr3h-' + fakeRoute.slice(0, 25) + 'b', 'sr3x-' + fakeRoute, 'sr3h-' + fakeRoute + 'a'])
    assert.equal((await worker.fetch(streamRequest('host', user, hex64('9')), env)).status, 401, user);
  assert.ok(names.length > 0 && names.every(n => n === 'studio-owner-prototype-v3' || n === 'studio-owner-prototype-v1'), names.join());
  await connect(env, 'host', fakeRoute, hex64('9'));
  assert.equal(names.at(-1), 'route:' + fakeRoute);
}));

test('route mode works with every env secret unset, while the owner v3 path then fails closed with 503', async () => withClock(T0, async () => {
  const { env, route, s } = await routeEnv();
  for (const k of Object.keys(owner)) assert.equal(env[k], undefined);
  const host = await connect(env, 'host', route, s.host), app = await connect(env, 'app', route, s.app);
  assert.equal(host.response.status, 101); assert.equal(app.response.status, 101);
  assert.equal((await worker.fetch(routeRequest('GET', route, s.host), env)).status, 204);
  const ownerV3 = new Request('https://relay.example/studio/v3/host',
    { headers: { Authorization: owner.HOST_AUTH_V3, Upgrade: 'websocket', 'Sec-WebSocket-Protocol': V3 } });
  assert.equal((await worker.fetch(ownerV3, env)).status, 503);
  // And the owner route keeps working while enrollment is on.
  const both = await routeEnv(owner);
  assert.equal((await worker.fetch(ownerV3, both.env)).status, 101);
}));

test("the owner's objects never touch storage or set an alarm", async () => withClock(T0, async () => {
  const touched = [];
  const storage = new Proxy({}, { get(_, op) { touched.push(String(op)); throw new Error('owner object used storage: ' + String(op)); } });
  const sockets = [];
  const relay = new StudioRelay({ storage, getWebSockets: () => sockets.filter(x => x.readyState !== 3), acceptWebSocket: x => sockets.push(x) }, owner);
  const open = async (path, auth, protocol) => relay.fetch(new Request('https://relay.example' + path,
    { headers: { Authorization: auth, Upgrade: 'websocket', 'Sec-WebSocket-Protocol': protocol } }));
  for (const [hostPath, appPath, hostAuth, appAuth, protocol] of [
    ['/studio/v3/host', '/studio/v3/stream', owner.HOST_AUTH_V3, owner.APP_AUTH_V3, V3],
    ['/studio/v1/host', '/studio/v1/stream', owner.HOST_AUTH, owner.APP_AUTH, 'studio-stream-v2, studio-stream-v1']]) {
    assert.equal((await open(hostPath, hostAuth, protocol)).status, 101);
    const host = sockets.at(-1);
    assert.equal((await open(appPath, appAuth, protocol)).status, 101);
    const app = sockets.at(-1);
    for (let i = 1; i <= 300; i++) { assert.equal(relay.webSocketMessage(app, frame(0, i)), undefined); relay.webSocketMessage(host, frame(1, i)); }
    assert.equal(relay.webSocketMessage(app, 'text'), undefined);
    assert.equal(relay.webSocketClose(host), undefined);
    assert.equal(relay.webSocketError(app), undefined);
    assert.equal(app.meta.route, undefined); assert.equal(app.meta.messages, undefined);
  }
  // Expired owner sockets are retired without storage.
  sockets.push({ ...standInSocket(), meta: { id: 'x', role: 'host', mode: 'v3', offered: { v3: true }, deadline: 0 } });
  assert.equal((await open('/studio/v3/host', owner.HOST_AUTH_V3, V3)).status, 101);
  assert.deepEqual(touched, []);
  // Through the default handler too: owner object storage stays untouched.
  const env = makeEnv(owner);
  await worker.fetch(new Request('https://relay.example/studio/v3/host', { headers: { Authorization: owner.HOST_AUTH_V3, Upgrade: 'websocket', 'Sec-WebSocket-Protocol': V3 } }), env);
  const ownerObject = env.RELAY.objects.get('studio-owner-prototype-v3');
  assert.deepEqual(ownerObject.storage.ops, []); assert.equal(ownerObject.storage.alarm, null);
}));
