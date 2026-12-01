import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import worker, { makeChallenge, b64url, fromB64url, verifier, routeFromChallenge, workDigest, leadingZeroBits,
                 routeHash, ipKeys, base32, utcDay } from './worker.mjs';
import { installGlobals, makeEnv, enroll, enrollBody, enrollRequest, challengeFor, solveWork, nodeVerifier,
         nodeChallengeValid, secrets, withClock, routeRequest } from './worker_testkit.mjs';
installGlobals();
const T0 = Date.UTC(2026, 10, 14, 12, 0, 0);
const DAY = 86_400_000, HOUR = 3_600_000;
const owner = { APP_AUTH: 'Basic ' + 'a'.repeat(90), HOST_AUTH: 'Basic ' + 'b'.repeat(90),
                APP_AUTH_V3: 'Basic ' + 'c'.repeat(90), HOST_AUTH_V3: 'Basic ' + 'd'.repeat(90) };
const get = (ip = '192.0.2.10', headers = {}) => new Request('https://relay.example/studio/v3/enroll', { headers: { 'CF-Connecting-IP': ip, ...headers } });
const counterState = (env, name) => env.RELAY.objects.get(name)?.storage.data.get('counter');
const allStored = env => JSON.stringify([...env.RELAY.objects.values()].map(o => [...o.storage.data]));
const events = env => env.USAGE.points.map(p => p.blobs[0]);

test('shared vectors: Web Crypto in the Worker and an independent node:crypto computation agree', async () => {
  const v = JSON.parse(readFileSync(new URL('./enroll-vectors.json', import.meta.url)));
  const random = Buffer.from(v.random_hex, 'hex');
  const challenge = await makeChallenge(v.enroll_key_utf8, v.issued_unix_seconds * 1000 + 999, random);
  assert.equal(Buffer.from(challenge).toString('hex'), v.challenge_hex);
  assert.equal(b64url(challenge), v.challenge_b64url);
  assert.deepEqual(fromB64url(v.challenge_b64url, 48), challenge);
  assert.ok(nodeChallengeValid(v.enroll_key_utf8, challenge));
  assert.equal(await verifier('app', v.app_secret), v.app_verifier);
  assert.equal(await verifier('host', v.host_secret), v.host_verifier);
  assert.equal(nodeVerifier('app', v.app_secret), v.app_verifier);
  const work = fromB64url(v.work_b64url, 16);
  assert.equal(Buffer.from(work).toString('hex'), v.work_hex);
  const digest = await workDigest(challenge, work, v.app_verifier, v.host_verifier);
  assert.equal(Buffer.from(digest).toString('hex'), v.work_digest_hex);
  assert.equal(leadingZeroBits(digest), v.work_leading_zero_bits);
  assert.ok(v.work_leading_zero_bits >= v.difficulty);
  // The verifiers are part of the work: the same work does not hold for other credentials.
  const swapped = await workDigest(challenge, work, v.host_verifier, v.app_verifier);
  assert.equal(Buffer.from(swapped).toString('hex'), v.swapped_verifiers_digest_hex);
  assert.ok(leadingZeroBits(swapped) < v.difficulty);
  assert.deepEqual(solveWork(challenge, v.app_verifier, v.host_verifier, v.difficulty), work);
  const route = await routeFromChallenge(challenge);
  const independent = base32(createHash('sha256').update('studio-relay/3/route').update(challenge).digest().subarray(0, 16));
  assert.equal(route, v.route); assert.equal(independent, v.route); assert.match(route, /^[a-z2-7]{26}$/);
  assert.equal(await routeHash(route), v.route_hash16);
  assert.equal(v.app_username, 'sr3a-' + route); assert.equal(v.host_username, 'sr3h-' + route);
  assert.equal(v.host_authorization, 'Basic ' + Buffer.from(v.host_username + ':' + v.host_secret).toString('base64'));
  // Every existing validator accepts the usernames (fresh_install, StudioRemoteAccess).
  for (const u of [v.app_username, v.host_username]) { assert.match(u, /^[a-z0-9-]{16,64}$/); assert.equal(u.length, 31); }
  // Owner usernames can never take the per-route path.
  assert.doesNotMatch('studio-app-' + '0'.repeat(32), /^sr3[ah]-/);
});

test('enrollment is off unless ENROLL_ENABLED is exactly "true" and ENROLL_KEY is valid; off answers 503 and touches nothing', async () => {
  const key = 'k'.repeat(64);
  const cases = [{}, { ENROLL_KEY: key }, { ENROLL_ENABLED: 'true' }, { ENROLL_ENABLED: 'TRUE', ENROLL_KEY: key },
    { ENROLL_ENABLED: '1', ENROLL_KEY: key }, { ENROLL_ENABLED: 'yes', ENROLL_KEY: key }, { ENROLL_ENABLED: true, ENROLL_KEY: key },
    { ENROLL_ENABLED: 'true ', ENROLL_KEY: key }, { ENROLL_ENABLED: 'false', ENROLL_KEY: key },
    { ENROLL_ENABLED: 'true', ENROLL_KEY: 'k'.repeat(31) }, { ENROLL_ENABLED: 'true', ENROLL_KEY: 42 },
    ...Object.keys(owner).map(name => ({ ENROLL_ENABLED: 'true', ENROLL_KEY: owner[name] }))];
  for (const patch of cases) {
    const env = makeEnv({ ...owner }); delete env.ENROLL_ENABLED; delete env.ENROLL_KEY; Object.assign(env, patch);
    for (const request of [get(), enrollRequest({}), new Request('https://relay.example/studio/v3/enroll', { method: 'DELETE' })]) {
      const response = await worker.fetch(request, env);
      assert.equal(response.status, 503, JSON.stringify(patch));
      assert.equal(response.headers.get('Cache-Control'), 'no-store');
      assert.equal(response.headers.get('Retry-After'), '900');
    }
    assert.deepEqual(env.RELAY.names, [], 'no Durable Object while off');
  }
  // The same env with the switch on works.
  const env = makeEnv({ ...owner });
  assert.equal((await worker.fetch(get(), env)).status, 200);
});

test('GET returns a stateless signed challenge: exact keys, default difficulty 22, nothing stored', async () => withClock(T0, async () => {
  const env = makeEnv(); delete env.ENROLL_DIFFICULTY;
  const response = await worker.fetch(get(), env);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('Cache-Control'), 'no-store');
  assert.equal(response.headers.get('Content-Type'), 'application/json');
  const body = await response.json();
  assert.deepEqual(Object.keys(body), ['challenge', 'difficulty', 'expires_in', 'kind', 'schema_version']);
  assert.equal(body.difficulty, 22); assert.equal(body.expires_in, 600);
  assert.equal(body.kind, 'studio_enroll_challenge'); assert.equal(body.schema_version, 1);
  const bytes = fromB64url(body.challenge, 48);
  assert.ok(bytes);
  assert.equal(Number(Buffer.from(bytes).readBigUInt64BE(0)), T0 / 1000);
  assert.ok(nodeChallengeValid(env.ENROLL_KEY, bytes));
  assert.notEqual((await (await worker.fetch(get(), env)).json()).challenge, body.challenge, 'random part');
  assert.deepEqual(env.RELAY.names, []);
  for (const [value, expected] of [['16', 16], ['26', 26], ['15', 22], ['27', 22], ['abc', 22], ['', 22], ['22.5', 22]]) {
    const e = makeEnv({ ENROLL_DIFFICULTY: value });
    assert.equal((await (await worker.fetch(get(), e)).json()).difficulty, expected, value);
  }
}));

test('stateless refusals come first, write nothing and never reach a Durable Object', async () => withClock(T0, async clock => {
  const env = makeEnv();
  let { request } = await enrollBody(env);
  // The "difficulty raised" check below needs work under 26 bits (all but about 1 in 1,024 solutions).
  const bitsOf = async r => leadingZeroBits(await workDigest(fromB64url(r.challenge, 48), fromB64url(r.work, 16), r.app_verifier, r.host_verifier));
  while (await bitsOf(request) >= 26) ({ request } = await enrollBody(env));
  const send = (body, options) => worker.fetch(enrollRequest(body, options), env);
  const statusOf = async (body, options) => (await send(body, options)).status;
  assert.equal((await worker.fetch(new Request('https://relay.example/studio/v3/enroll', { method: 'PUT', body: '{}' }), env)).status, 405);
  assert.equal((await worker.fetch(new Request('https://relay.example/studio/v3/enroll?x=1'), env)).status, 400);
  assert.equal((await worker.fetch(get('192.0.2.10', { Origin: 'https://evil.example' }), env)).status, 403);
  assert.equal(await statusOf(request, { headers: { Origin: 'https://evil.example' } }), 403);
  for (const type of ['text/plain', 'application/x-www-form-urlencoded', 'application/jsonp', ''])
    assert.equal(await statusOf(request, { headers: { 'Content-Type': type } }), 415, type);
  assert.equal(await statusOf(null, { raw: JSON.stringify({ ...request, pad: 'x'.repeat(2100) }) }), 413);
  assert.equal(await statusOf(request, { headers: { 'Content-Length': '4096' } }), 413);
  // A streamed body without a length is cut at 2048 bytes too.
  const streamed = new Request('https://relay.example/studio/v3/enroll', { method: 'POST', duplex: 'half',
    headers: { 'Content-Type': 'application/json' },
    body: new ReadableStream({ start(c) { for (let i = 0; i < 5; i++) c.enqueue(new TextEncoder().encode(' '.repeat(600))); c.close(); } }) });
  assert.equal((await worker.fetch(streamed, env)).status, 413);
  const interrupted = new Request('https://relay.example/studio/v3/enroll', { method: 'POST', duplex: 'half',
    headers: { 'Content-Type': 'application/json' },
    body: new ReadableStream({ start(c) { c.error(new Error('test stream interrupted')); } }) });
  assert.equal((await worker.fetch(interrupted, env)).status, 400);
  assert.equal(await statusOf(request, { headers: { 'Content-Length': '1' } }), 400);
  for (const raw of ['', 'null', '[]', '{', '"x"', 'ÿþ'])
    assert.equal(await statusOf(null, { raw }), 400, raw);
  const bad = [{ ...request, extra: 1 }, { ...request, kind: 'studio_enrol' }, { ...request, schema_version: '1' },
    { ...request, schema_version: 2 }, { ...request, client: 'companion/1.1' }, { ...request, client: 'curl/8.0.0' },
    { ...request, app_verifier: request.host_verifier }, { ...request, app_verifier: request.app_verifier.toUpperCase() },
    { ...request, host_verifier: request.host_verifier.slice(1) }, { ...request, challenge: request.challenge + 'A' },
    { ...request, challenge: request.challenge.replace(/.$/, '=') }, { ...request, work: request.work.slice(0, 21) + 'B' },
    { ...request, work: request.work + '==' }];
  const missing = { ...request }; delete missing.client; bad.push(missing);
  for (const body of bad) assert.equal(await statusOf(body), 400, JSON.stringify(body));
  // Challenge signed with another key, too old, or too far ahead.
  const foreign = b64url(await makeChallenge('z'.repeat(64), T0));
  assert.equal(await statusOf({ ...request, challenge: foreign }), 409);
  clock.advance(600_001);
  assert.equal(await statusOf(request), 409, 'expired challenge');
  clock.advance(-600_001);
  const future = await makeChallenge(env.ENROLL_KEY, T0 + 61_000);
  const fv = solveWork(future, request.app_verifier, request.host_verifier, 16);
  assert.equal(await statusOf({ ...request, challenge: b64url(future), work: b64url(fv) }), 409, 'future challenge');
  // Work that fails the difficulty, work solved for other verifiers, and a raised difficulty.
  assert.equal(await statusOf({ ...request, work: b64url(new Uint8Array(16)) }), 409);
  const other = secrets();
  assert.equal(await statusOf({ ...request, app_verifier: nodeVerifier('app', other.app) }), 409);
  env.ENROLL_DIFFICULTY = '26';
  assert.equal(await statusOf(request), 409, 'difficulty raised after the challenge');
  assert.deepEqual(env.RELAY.names, [], 'no Durable Object for any stateless refusal');
  assert.ok(events(env).every(e => e.startsWith('enroll_refused:')));
  for (const reason of ['method', 'shape', 'origin', 'type', 'size', 'challenge', 'work'])
    assert.ok(events(env).includes('enroll_refused:' + reason), reason);
}));

test('a valid enrollment creates one route holding verifiers only; a retry is idempotent; other verifiers get 409', async () => withClock(T0, async () => {
  const env = makeEnv();
  const { response, s, request, body } = await enroll(env);
  assert.equal(response.status, 201);
  assert.equal(response.headers.get('Cache-Control'), 'no-store');
  const route = await routeFromChallenge(fromB64url(request.challenge, 48));
  assert.deepEqual(body, { app_username: 'sr3a-' + route, host_username: 'sr3h-' + route, idle_expiry_days: 400,
                           kind: 'studio_relay_route', route, schema_version: 1 });
  assert.deepEqual(Object.keys(body), ['app_username', 'host_username', 'idle_expiry_days', 'kind', 'route', 'schema_version']);
  const object = env.RELAY.objects.get('route:' + route);
  assert.deepEqual([...object.storage.data.keys()], ['route']);
  assert.deepEqual(object.storage.data.get('route'), { schema: 1, route, app_verifier: nodeVerifier('app', s.app),
    host_verifier: nodeVerifier('host', s.host), created_ms: T0, last_host_ms: 0, state: 'active' });
  assert.equal(object.storage.alarm, null, 'a never-used route has no expiry alarm');
  const stored = allStored(env);
  for (const secret of [s.app, s.host, env.ENROLL_KEY, request.work]) assert.ok(!stored.includes(secret));
  assert.ok(!stored.includes('192.0.2.10'), 'the IP is only in the counter object name');
  assert.ok(env.RELAY.names.includes('enroll-ip:4:192.0.2.10'));
  // The order of objects: a read-only look at the route, the per-IP counter,
  // the daily counter, then the route's init. The look writes nothing.
  assert.deepEqual(env.RELAY.names, ['route:' + route, 'enroll-ip:4:192.0.2.10', 'enroll-day:' + utcDay(T0), 'route:' + route]);
  assert.deepEqual(object.storage.writes(), ['put']);
  env.RELAY.names.length = 0;
  const again = await worker.fetch(enrollRequest(request), env);
  assert.equal(again.status, 200);
  assert.deepEqual(await again.json(), body);
  const other = secrets(), app = nodeVerifier('app', other.app), host = nodeVerifier('host', other.host);
  const work = solveWork(fromB64url(request.challenge, 48), app, host, 16);
  const clash = await worker.fetch(enrollRequest({ ...request, app_verifier: app, host_verifier: host, work: b64url(work) }, { ip: '192.0.2.11' }), env);
  assert.equal(clash.status, 409);
  assert.deepEqual(object.storage.data.get('route').app_verifier, nodeVerifier('app', s.app), 'the first route is kept');
  // Neither the retry nor the clash was counted: only the route was asked.
  assert.deepEqual(env.RELAY.names, ['route:' + route, 'route:' + route]);
  assert.equal(counterState(env, 'enroll-ip:4:192.0.2.10').count, 1);
  assert.equal(counterState(env, 'enroll-day:' + utcDay(T0)).count, 1);
  assert.deepEqual(object.storage.writes(), ['put'], 'the retry and the clash wrote nothing');
  assert.deepEqual(events(env).filter(e => !e.startsWith('enroll_refused')), ['enroll_ok', 'enroll_again']);
}));

test('a repeated enrollment is never counted: crash retries and replays from many addresses answer 200 and leave every counter as it was', async () => withClock(T0, async () => {
  const env = makeEnv({ ENROLL_DAILY_CAP: '3' });
  const first = await enroll(env, { ip: '192.0.2.50' });
  assert.equal(first.response.status, 201);
  const route = first.body.route, dayName = 'enroll-day:' + utcDay(T0), ipName = 'enroll-ip:4:192.0.2.50';
  // The Mac's crash retry from its own address, more often than its 3 an hour.
  for (let i = 0; i < 5; i++) {
    const again = await worker.fetch(enrollRequest(first.request, { ip: '192.0.2.50' }), env);
    assert.equal(again.status, 200); assert.deepEqual(await again.json(), first.body);
  }
  // One solved challenge sent again from many IPv4 addresses and IPv6 networks.
  const asked = env.RELAY.names.length;
  for (let i = 0; i < 40; i++) {
    const ip = i % 2 ? '198.51.100.' + i : '2001:db8:' + (i + 1).toString(16) + '::1';
    assert.equal((await worker.fetch(enrollRequest(first.request, { ip }), env)).status, 200, ip);
  }
  assert.ok(env.RELAY.names.slice(asked).every(n => n === 'route:' + route), 'only the route object was asked');
  assert.equal(counterState(env, ipName).count, 1);
  assert.equal(counterState(env, dayName).count, 1);
  assert.ok(![...env.RELAY.objects.keys()].some(n => n.startsWith('enroll-v6-32:')), 'no /32 counter for a replay');
  assert.deepEqual(env.RELAY.objects.get('route:' + route).storage.writes(), ['put'], 'replays write nothing');
  assert.equal(events(env).filter(e => e === 'enroll_again').length, 45);
  // The day's backstop still has room for exactly two more new routes.
  assert.equal((await enroll(env, { ip: '192.0.2.51' })).response.status, 201);
  assert.equal((await enroll(env, { ip: '192.0.2.52' })).response.status, 201);
  assert.equal((await enroll(env, { ip: '192.0.2.53' })).response.status, 503);
  // Once the route is deleted, the same body would make a new route: that is counted (here: over the cap).
  assert.equal((await worker.fetch(routeRequest('DELETE', route, first.s.host), env)).status, 204);
  const remade = await worker.fetch(enrollRequest(first.request, { ip: '192.0.2.54' }), env);
  assert.equal(remade.status, 503);
  assert.equal(counterState(env, 'enroll-ip:4:192.0.2.54').count, 1, 'counted like any new route');
  assert.equal(env.RELAY.objects.get('route:' + route).storage.data.size, 0, 'and not made again over the cap');
}));

test('a route look the object cannot answer (an older object during a deploy, or no answer) takes the counted path unchanged', async () => withClock(T0, async () => {
  for (const peek of [() => Promise.resolve(new Response(null, { status: 426 })), () => Promise.resolve(new Response(null, { status: 404 })),
                      () => Promise.reject(new Error('object unreachable'))]) {
    const env = makeEnv(), real = env.RELAY.get.bind(env.RELAY);
    env.RELAY.get = id => {
      const stub = real(id);
      return { fetch: (input, init) => new URL(input).pathname === '/__peek' ? peek() : stub.fetch(input, init) };
    };
    const { response, body, request } = await enroll(env, { ip: '192.0.2.60' });
    assert.equal(response.status, 201);
    assert.equal(counterState(env, 'enroll-ip:4:192.0.2.60').count, 1);
    assert.equal(counterState(env, 'enroll-day:' + utcDay(T0)).count, 1);
    // A retry is then counted too (the old behaviour), and still answers 200.
    assert.equal((await worker.fetch(enrollRequest(request, { ip: '192.0.2.60' }), env)).status, 200);
    assert.equal(counterState(env, 'enroll-ip:4:192.0.2.60').count, 2);
    assert.ok(env.RELAY.objects.get('route:' + body.route).storage.data.has('route'));
  }
}));

test('per-address and per-/32 limits can be changed by secret (or var) without a code deploy; bad values keep the defaults', async () => withClock(T0, async clock => {
  const env = makeEnv({ ENROLL_IP_PER_HOUR: '5', ENROLL_IP_PER_DAY: '6' });
  const ip = '198.51.100.70';
  for (let i = 0; i < 5; i++) assert.equal((await enroll(env, { ip })).response.status, 201, String(i));
  const sixth = await enroll(env, { ip });
  assert.equal(sixth.response.status, 429, '5 an hour');
  assert.equal(sixth.response.headers.get('Retry-After'), '3600');
  clock.advance(HOUR);
  assert.equal((await enroll(env, { ip })).response.status, 201);
  const seventh = await enroll(env, { ip });
  assert.equal(seventh.response.status, 429, '6 a day');
  assert.equal(seventh.response.headers.get('Retry-After'), String((DAY - HOUR) / 1000));
  // A change applies at once, also to a counter that already exists.
  const lowered = makeEnv();
  assert.equal((await enroll(lowered, { ip })).response.status, 201);
  lowered.ENROLL_IP_PER_HOUR = '1';
  assert.equal((await enroll(lowered, { ip })).response.status, 429);
  // The /32 ceiling.
  const v6 = makeEnv({ ENROLL_V6_32_PER_DAY: '2' });
  for (const a of ['2001:db8:1::1', '2001:db8:2::1']) assert.equal((await enroll(v6, { ip: a })).response.status, 201, a);
  const capped = await enroll(v6, { ip: '2001:db8:3::1' });
  assert.equal(capped.response.status, 429);
  assert.equal(capped.response.headers.get('Retry-After'), String(DAY / 1000));
  assert.equal((await enroll(v6, { ip: '2001:db9:1::1' })).response.status, 201, 'another /32');
  // Out of range or malformed values fall back to the defaults (3 an hour; 50 per /32).
  for (const value of ['0', '1001', '-1', 'abc', '', '2.5', ' 4']) {
    const e = makeEnv({ ENROLL_IP_PER_HOUR: value, ENROLL_IP_PER_DAY: value === '1001' ? '0' : value });
    for (let i = 0; i < 3; i++) assert.equal((await enroll(e, { ip })).response.status, 201, JSON.stringify(value));
    assert.equal((await enroll(e, { ip })).response.status, 429, JSON.stringify(value));
  }
  const bad32 = makeEnv({ ENROLL_V6_32_PER_DAY: '0' });
  for (let i = 1; i <= 4; i++) assert.equal((await enroll(bad32, { ip: '2001:db8:' + i + '::1' })).response.status, 201);
  assert.equal(bad32.RELAY.objects.get('enroll-v6-32:6:2001:db8::/32').storage.data.get('counter').count, 4);
}));

test('per IPv4 address: 3 an hour and 10 a day, Retry-After given, counters delete themselves after 24 h', async () => withClock(T0, async clock => {
  const env = makeEnv();
  const ip = '198.51.100.7';
  for (let i = 0; i < 3; i++) assert.equal((await enroll(env, { ip })).response.status, 201);
  const fourth = await enroll(env, { ip });
  assert.equal(fourth.response.status, 429);
  assert.equal(fourth.response.headers.get('Retry-After'), '3600');
  assert.equal((await enroll(env, { ip: '198.51.100.8' })).response.status, 201, 'another address is not limited');
  for (let hour = 1; hour <= 3; hour++) {
    clock.advance(HOUR);
    for (let i = 0; i < (hour < 3 ? 3 : 1); i++) assert.equal((await enroll(env, { ip })).response.status, 201, `hour ${hour}`);
  }
  clock.advance(HOUR);
  const eleventh = await enroll(env, { ip });
  assert.equal(eleventh.response.status, 429, '10 a day');
  assert.equal(eleventh.response.headers.get('Retry-After'), String((DAY - 4 * HOUR) / 1000));
  const name = 'enroll-ip:4:' + ip, counter = env.RELAY.objects.get(name);
  assert.equal(counterState(env, name).count, 10);
  assert.equal(counter.storage.alarm, T0 + DAY, 'alarm 24 h after the first entry');
  assert.ok(!JSON.stringify([...counter.storage.data]).includes(ip));
  clock.advance(DAY - 4 * HOUR);
  await env.RELAY.runAlarms(clock.now);
  assert.equal(counter.storage.data.size, 0, 'the counter deleted itself');
  const day = env.RELAY.objects.get('enroll-day:' + utcDay(T0));
  assert.equal(day.storage.data.size, 0, 'the day counter deleted itself too');
  assert.equal((await enroll(env, { ip })).response.status, 201);
  assert.ok(events(env).includes('enroll_refused:rate_ip'));
}));

test('IPv6 is counted per /48 and capped per /32 at 50 a day', async () => withClock(T0, async () => {
  const env = makeEnv();
  for (const ip of ['2001:db8:1::1', '2001:db8:1:ffff::2', '2001:DB8:0001:0:0:0:0:3'])
    assert.equal((await enroll(env, { ip })).response.status, 201, ip);
  assert.equal((await enroll(env, { ip: '2001:db8:1:abcd::9' })).response.status, 429, 'same /48');
  assert.equal((await enroll(env, { ip: '2001:db8:2::1' })).response.status, 201, 'another /48');
  const v32 = env.RELAY.objects.get('enroll-v6-32:6:2001:db8::/32');
  assert.equal(v32.storage.data.get('counter').count, 4);
  v32.storage.data.get('counter').count = 50;
  const capped = await enroll(env, { ip: '2001:db8:3::1' });
  assert.equal(capped.response.status, 429, 'the /32 ceiling');
  assert.equal(capped.response.headers.get('Retry-After'), String(DAY / 1000));
  assert.equal((await enroll(env, { ip: '2001:db9:3::1' })).response.status, 201, 'another /32');
  assert.ok(events(env).includes('enroll_refused:rate_v6'));
  // The address in any written form ("2001:db8", "2001:0db8"); a bare "2001" can occur in a random hex verifier.
  assert.ok(!/2001:0{0,2}db8/i.test(allStored(env)), 'no address in storage');
}));

test('rate-limit keys: IPv4, IPv6 /48 and /32, mapped IPv4, unreadable values share one bucket', () => {
  assert.deepEqual(ipKeys('203.0.113.9'), { ip: '4:203.0.113.9', v6: null });
  assert.deepEqual(ipKeys('2001:0db8:00a0:1234:5678::1'), { ip: '6:2001:db8:a0::/48', v6: '6:2001:db8::/32' });
  assert.deepEqual(ipKeys('2001:db8::'), { ip: '6:2001:db8:0::/48', v6: '6:2001:db8::/32' });
  assert.deepEqual(ipKeys('::1'), { ip: '6:0:0:0::/48', v6: '6:0:0::/32' });
  assert.deepEqual(ipKeys('::ffff:198.51.100.4'), { ip: '4:198.51.100.4', v6: null });
  assert.deepEqual(ipKeys('2001:db8:1:2:3:4:192.0.2.1'), { ip: '6:2001:db8:1::/48', v6: '6:2001:db8::/32' });
  for (const bad of [undefined, '', 'localhost', '256.1.1.1', '01.2.3.4', '1.2.3', '2001:db8:::1', '2001:db8::1::2',
                     '1:2:3:4:5:6:7:8:9', '12345::', 'fe80::1%en0', '::ffff:999.1.1.1'])
    assert.deepEqual(ipKeys(bad), { ip: 'unknown', v6: null }, String(bad));
});

const pseudoAddress = n => [240 + n % 16, 0, 0, n + 1].join('.');
const nativeAddress = (site, host = 1, network = 0xdb8) =>
  [0x2001, network, site, 0, 0, 0, 0, host].map(n => n.toString(16)).join(':');
const mappedAddress = address => [0, 0, 0, 0, 0, 0xffff].map(n => n.toString(16)).join(':') + ':' + address;

test('pseudo IPv4 uses preserved native IPv6 without overriding ordinary client addresses', () => {
  const original = nativeAddress(0x100), other = nativeAddress(0x200, 2, 0xdb9);
  for (const pseudo of [pseudoAddress(0), pseudoAddress(15)])
    assert.deepEqual(ipKeys(pseudo, original), ipKeys(original));
  assert.deepEqual(ipKeys(pseudoAddress(1), original.toUpperCase()), ipKeys(original));
  const ordinary = [203, 0, 113, 1].join('.');
  assert.deepEqual(ipKeys(ordinary, other), ipKeys(ordinary));
  assert.deepEqual(ipKeys(original, other), ipKeys(original));
  assert.deepEqual(ipKeys(mappedAddress(ordinary), other), ipKeys(ordinary));
  const belowPseudoRange = [239, 255, 255, 255].join('.');
  assert.deepEqual(ipKeys(belowPseudoRange, other), { ip: '4:' + belowPseudoRange, v6: null });
});

test('pseudo IPv4 without a native original fails toward the shared unreadable bucket', () => {
  const pseudo = pseudoAddress(0), original = nativeAddress(0x100);
  const ordinary = [203, 0, 113, 1].join('.');
  for (const bad of [undefined, null, '', 'unreadable', ordinary, mappedAddress(ordinary), mappedAddress(pseudo),
                     original + '%interface', original + ',' + original, ' ' + original])
    assert.deepEqual(ipKeys(pseudo, bad), { ip: 'unknown', v6: null });
  assert.deepEqual(ipKeys(mappedAddress(pseudo), original), { ip: 'unknown', v6: null });
  assert.deepEqual(ipKeys(undefined, original), { ip: 'unknown', v6: null });
  assert.deepEqual(ipKeys('unreadable', original), { ip: 'unknown', v6: null });
});

test('pseudo IPv4 enrollment retains both native IPv6 prefix limits', async () => withClock(T0, async () => {
  const env = makeEnv();
  for (let i = 0; i < 3; i++) {
    const response = await enroll(env, { ip: pseudoAddress(i),
      headers: { 'CF-Connecting-IPv6': nativeAddress(0x100, i + 1) } });
    assert.equal(response.response.status, 201);
  }
  assert.equal((await enroll(env, { ip: pseudoAddress(3),
    headers: { 'CF-Connecting-IPv6': nativeAddress(0x100, 4) } })).response.status, 429);
  assert.equal((await enroll(env, { ip: pseudoAddress(4),
    headers: { 'CF-Connecting-IPv6': nativeAddress(0x101) } })).response.status, 201);
  const counter = env.RELAY.objects.get('enroll-v6-32:' + ipKeys(nativeAddress(0x100)).v6);
  assert.equal(counter.storage.data.get('counter').count, 4);
  counter.storage.data.get('counter').count = 50;
  assert.equal((await enroll(env, { ip: pseudoAddress(5),
    headers: { 'CF-Connecting-IPv6': nativeAddress(0x102) } })).response.status, 429);
  assert.equal((await enroll(env, { ip: pseudoAddress(6),
    headers: { 'CF-Connecting-IPv6': nativeAddress(0x100, 1, 0xdb9) } })).response.status, 201);
  assert.ok(events(env).includes('enroll_refused:rate_v6'));
  const persisted = allStored(env), analytics = JSON.stringify(env.USAGE.points);
  for (const address of [pseudoAddress(0), nativeAddress(0x100)]) {
    assert.equal(persisted.includes(address), false, 'no client address in stored values');
    assert.equal(analytics.includes(address), false, 'no client address in analytics');
  }
}));

test('pseudo IPv4 enrollment cannot rotate missing or invalid originals into fresh allowances', async () => withClock(T0, async () => {
  const env = makeEnv();
  const originals = [undefined, 'unreadable', mappedAddress([203, 0, 113, 1].join('.'))];
  for (let i = 0; i < originals.length; i++) {
    const headers = originals[i] === undefined ? {} : { 'CF-Connecting-IPv6': originals[i] };
    assert.equal((await enroll(env, { ip: pseudoAddress(i), headers })).response.status, 201);
  }
  assert.equal((await enroll(env, { ip: pseudoAddress(3) })).response.status, 429);
  assert.equal(counterState(env, 'enroll-ip:unknown').count, 3);
  assert.ok(![...env.RELAY.objects.keys()].some(name => name.startsWith('enroll-v6-')));
}));

test('daily backstop: 5,000 a UTC day by default, then 503 with Retry-After to the next UTC midnight; alert point at 200', async () => withClock(T0, async clock => {
  const env = makeEnv();
  const dayName = 'enroll-day:' + utcDay(T0);
  assert.equal((await enroll(env, { ip: '192.0.2.1' })).response.status, 201);
  const day = env.RELAY.objects.get(dayName);
  day.storage.data.get('counter').count = 198;
  assert.equal((await enroll(env, { ip: '192.0.2.2' })).response.status, 201);
  assert.equal(events(env).filter(e => e === 'enroll_alert').length, 0);
  assert.equal((await enroll(env, { ip: '192.0.2.3' })).response.status, 201);
  const alerts = env.USAGE.points.filter(p => p.blobs[0] === 'enroll_alert');
  assert.equal(alerts.length, 1); assert.equal(alerts[0].doubles[0], 200);
  assert.equal((await enroll(env, { ip: '192.0.2.4' })).response.status, 201);
  assert.equal(events(env).filter(e => e === 'enroll_alert').length, 1, 'the alert fires once a day');
  day.storage.data.get('counter').count = 4999;
  assert.equal((await enroll(env, { ip: '192.0.2.5' })).response.status, 201, 'the 5,000th');
  clock.advance(5 * HOUR);
  const refused = await enroll(env, { ip: '192.0.2.6' });
  assert.equal(refused.response.status, 503);
  assert.equal(refused.response.headers.get('Retry-After'), String(7 * HOUR / 1000), 'next UTC midnight');
  assert.equal(day.storage.data.get('counter').count, 5000, 'a refusal writes nothing');
  clock.advance(7 * HOUR);
  assert.equal((await enroll(env, { ip: '192.0.2.7' })).response.status, 201, 'a new UTC day has its own counter');
  // A lower cap set by secret (or var) without a code change.
  const low = makeEnv({ ENROLL_DAILY_CAP: '2' });
  assert.equal((await enroll(low, { ip: '192.0.2.21' })).response.status, 201);
  assert.equal((await enroll(low, { ip: '192.0.2.22' })).response.status, 201);
  assert.equal((await enroll(low, { ip: '192.0.2.23' })).response.status, 503);
  assert.ok(events(low).includes('enroll_refused:cap'));
}));

test('counter or route storage trouble fails closed with 503 and Retry-After', async () => withClock(T0, async () => {
  const env = makeEnv();
  env.RELAY.state('enroll-ip:4:192.0.2.40').storage.failing = true;
  const first = await enroll(env, { ip: '192.0.2.40' });
  assert.equal(first.response.status, 503); assert.equal(first.response.headers.get('Retry-After'), '60');
  const { request } = await enrollBody(env, { ip: '192.0.2.41' });
  const route = await routeFromChallenge(fromB64url(request.challenge, 48));
  env.RELAY.state('route:' + route).storage.failing = true;
  assert.equal((await worker.fetch(enrollRequest(request, { ip: '192.0.2.41' }), env)).status, 503);
  assert.ok(events(env).includes('enroll_refused:storage'));
}));

test('data points never carry an address, a secret or a header', async () => withClock(T0, async () => {
  const env = makeEnv();
  const ips = ['192.0.2.77', '2001:db8:77::1'];
  const done = [];
  for (const ip of ips) done.push(await enroll(env, { ip }));
  await worker.fetch(get('192.0.2.77', { Origin: 'https://evil.example' }), env);
  const text = JSON.stringify(env.USAGE.points);
  for (const ip of ips) assert.ok(!text.includes(ip) && !text.includes('2001:db8'), ip);
  for (const { s } of done) assert.ok(!text.includes(s.app) && !text.includes(s.host));
  assert.ok(!text.includes(env.ENROLL_KEY) && !text.includes('evil.example'));
  for (const p of env.USAGE.points) {
    assert.deepEqual(Object.keys(p), ['blobs', 'doubles', 'indexes']);
    assert.equal(p.blobs.length, 2); assert.match(p.blobs[1], /^([0-9a-f]{16})?$/);
  }
}));
