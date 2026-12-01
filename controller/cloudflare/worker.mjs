// Studio relay. No printer credentials, jobs, files, IP addresses or secrets
// are stored. One app stream consumes one outgoing Mac stream exactly once.
// Reconnect never attaches to an old stream and never replays buffered data.
//
// Two kinds of route share the one Durable Object class (no new class, so no
// migration and `wrangler rollback` keeps working in both directions):
// - the owner's prototype routes, admitted with env-secret credentials. This
//   path is unchanged: `admission()` and two fixed object names, and those
//   objects never touch storage or alarms;
// - per-Mac routes from self-enrollment (`/studio/v3/enroll`). Their usernames
//   carry the route id (`sr3a-<route>`, `sr3h-<route>`), and each route's
//   object stores only SHA-256 verifiers of its two secrets, a creation time,
//   the last host time and the day's usage totals.
// Enrollment counters live in the same class under their own object names
// (`enroll-ip:`, `enroll-v6-32:`, `enroll-day:`); the IP appears only in the
// object name, never in storage, and each counter deletes itself after 24 h.
const V1 = 'studio-stream-v1', V2 = 'studio-stream-v2', V3 = 'studio-stream-auth-v3';
// Unacknowledged data frames allowed per direction for each stream version.
// v2's eight 64 KiB frames allow about 10-16 Mbps at a 260-400 ms round trip,
// several times the ~2 Mbps camera, and bound relay buffering to 512 KiB per
// direction. Shipped iPad builds and Mac connectors fix this same value.
const WINDOW = { [V1]: 1, [V2]: 8, [V3]: 8 };
const MAX_MESSAGE = 65536;
// One supported 1 GiB package plus TLS/framing overhead, without storing it.
const MAX_STREAM_BYTES = 2 * 1024 * 1024 * 1024;
const LIFETIME = 30 * 60 * 1000;

// ---- Per-route relay and self-enrollment (design §4) ----
const HOUR_MS = 3_600_000, DAY_MS = 86_400_000;
const ROUTE_IDLE_DAYS = 400, ROUTE_IDLE_MS = ROUTE_IDLE_DAYS * DAY_MS;
const CHALLENGE_SECONDS = 600, CHALLENGE_SKEW_MS = 60_000;
const ENROLL_BODY_MAX = 2048;
const BUDGET_EVERY = 256;            // frames per socket between budget checks
const OFF_RETRY_SECONDS = 900;       // Retry-After while enrollment is off
// Defaults when the env value is missing or out of range. Any of these can be
// overridden without a code deploy by a secret (or var) of the same name.
const SETTINGS = {
  ENROLL_DIFFICULTY: [22, 16, 26],
  // Per IPv4 address or IPv6 /48, and per IPv6 /32 (design §4.5).
  ENROLL_IP_PER_HOUR: [3, 1, 1000],
  ENROLL_IP_PER_DAY: [10, 1, 1_000_000],
  ENROLL_V6_32_PER_DAY: [50, 1, 1_000_000],
  ENROLL_DAILY_CAP: [5000, 1, 1_000_000],
  ENROLL_ALERT: [200, 1, 1_000_000],
  ROUTE_DAILY_BYTES: [50 * 1024 ** 3, 1, 2 ** 50],
  ROUTE_DAILY_MESSAGES: [4_000_000, 1, 1e12],
};
// 26 lowercase base32 characters for 128 bits; the last one carries 3 bits,
// so only its canonical spellings are accepted.
const ROUTE_ID = /^[a-z2-7]{25}[aeimquy4]$/;
const ROUTE_USER = /^sr3([ah])-([a-z2-7]{25}[aeimquy4])$/;
const HEX64 = /^[0-9a-f]{64}$/;
const ROUTE_PATHS = new Set(['/studio/v3/stream', '/studio/v3/host', '/studio/v3/route']);
// Only the Worker builds requests to this origin; it never forwards a client
// request to these paths (every other path either ends in the Worker or is
// one of the fixed stream paths above).
const INTERNAL = 'https://studio-relay.internal';
const INTERNAL_PATHS = new Set(['/__peek', '/__init', '/__counter']);
const enc = new TextEncoder();

export function authorized(actual, expected) {
  if (typeof actual !== 'string' || typeof expected !== 'string' || expected.length < 80) return false;
  const a = new TextEncoder().encode(actual), b = new TextEncoder().encode(expected);
  let mismatch = a.length ^ b.length;
  for (let i = 0; i < b.length; i++) mismatch |= (a[i] ?? 0) ^ b[i];
  return mismatch === 0;
}
// Old clients send exactly v1. New clients send a list of known versions only
// (each at most once, optional spaces). Anything else is refused.
export function offered(header) {
  if (header === V1) return { v1: true, v2: false };
  if (typeof header !== 'string') return null;
  const parts = header.split(',', 3), result = { v1: false, v2: false };
  if (parts.length > 2) return null;
  for (const part of parts) {
    const value = part.replace(/^[ \t]+|[ \t]+$/g, '');
    const key = value === V1 ? 'v1' : value === V2 ? 'v2' : null;
    if (!key || result[key]) return null;
    result[key] = true;
  }
  return result;
}
// v2 only when both ends offered it; otherwise v1 when both offered v1; else
// the pair is incompatible (an app must receive a version it offered).
export function streamProtocol(app, host) {
  if (app.v3 || host.v3) return app.v3 && host.v3 ? V3 : null;
  if (app.v2 && host.v2) return V2;
  return app.v1 && host.v1 ? V1 : null;
}
function modeOffer(header, mode) {
  return mode === 'v3' ? (header === V3 ? {v3:true} : null) : offered(header);
}
// The WebSocket upgrade checks shared by the owner and per-route paths. Route
// mode never calls admission(), so it works with every env secret unset.
export function upgradeChecks(request, mode) {
  return !request.headers.has('Origin') && request.headers.get('Upgrade')?.toLowerCase() === 'websocket' &&
         !!modeOffer(request.headers.get('Sec-WebSocket-Protocol'), mode);
}
export function admission(request, env) {
  const url = new URL(request.url);
  const mode = url.pathname.startsWith('/studio/v3/') ? 'v3' : 'legacy';
  const role = url.pathname === '/studio/v1/stream' || url.pathname === '/studio/v3/stream' ? 'app'
             : url.pathname === '/studio/v1/host' || url.pathname === '/studio/v3/host' ? 'host' : null;
  if (mode === 'legacy' && env.LEGACY_DISABLED === 'true') return { status: 426 };
  if (mode === 'legacy' && env.APP_AUTH === env.HOST_AUTH) return { status: 503 };
  if (!role || url.search || request.method !== 'GET') return { status: 404 };
  if (mode === 'v3') {
    // A missing/bad v3 configuration never falls back to legacy admission.
    const keys = [env.APP_AUTH_V3, env.HOST_AUTH_V3];
    if (keys.some(x => typeof x !== 'string' || x.length < 80) || keys[0] === keys[1] ||
        keys.some(x => x === env.APP_AUTH || x === env.HOST_AUTH)) return {status:503};
  }
  const expected = mode === 'v3' ? (role === 'app' ? env.APP_AUTH_V3 : env.HOST_AUTH_V3)
                               : (role === 'app' ? env.APP_AUTH : env.HOST_AUTH);
  if (!authorized(request.headers.get('Authorization'), expected)) return { status: 401 };
  if (!upgradeChecks(request, mode)) return { status: 403 };
  return mode === 'v3' ? { role, mode } : { role };
}

// ---- Small byte helpers (Workers and Node share Web Crypto, atob and btoa) ----
function concat(parts) {
  const bytes = parts.map(p => typeof p === 'string' ? enc.encode(p) : p);
  const out = new Uint8Array(bytes.reduce((n, b) => n + b.length, 0));
  let at = 0;
  for (const b of bytes) { out.set(b, at); at += b.length; }
  return out;
}
async function sha256(...parts) { return new Uint8Array(await crypto.subtle.digest('SHA-256', concat(parts))); }
const hex = bytes => Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
function sameBytes(a, b) {
  if (a.length !== b.length) return false;
  let mismatch = 0;
  for (let i = 0; i < a.length; i++) mismatch |= a[i] ^ b[i];
  return mismatch === 0;
}
const sameText = (a, b) => typeof a === 'string' && typeof b === 'string' && sameBytes(enc.encode(a), enc.encode(b));
export function b64url(bytes) {
  let text = '';
  for (const b of bytes) text += String.fromCharCode(b);
  return btoa(text).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
// Canonical unpadded base64url of exactly `length` bytes, else null.
export function fromB64url(text, length) {
  if (typeof text !== 'string' || !/^[A-Za-z0-9_-]+$/.test(text)) return null;
  let binary;
  try { binary = atob(text.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - text.length % 4) % 4)); } catch { return null; }
  const bytes = Uint8Array.from(binary, c => c.charCodeAt(0));
  return bytes.length === length && b64url(bytes) === text ? bytes : null;
}
export function base32(bytes) {
  const alphabet = 'abcdefghijklmnopqrstuvwxyz234567';
  let value = 0, bits = 0, out = '';
  for (const b of bytes) {
    value = ((value << 8) | b) & 0xffff; bits += 8;
    while (bits >= 5) { out += alphabet[(value >>> (bits - 5)) & 31]; bits -= 5; }
  }
  return bits ? out + alphabet[(value << (5 - bits)) & 31] : out;
}
export function leadingZeroBits(bytes) {
  let n = 0;
  for (const b of bytes) { if (b) return n + Math.clz32(b) - 24; n += 8; }
  return n;
}
export const utcDay = ms => new Date(ms).toISOString().slice(0, 10);
const untilMidnight = ms => String(Math.max(1, Math.ceil(((Math.floor(ms / DAY_MS) + 1) * DAY_MS - ms) / 1000)));
function setting(env, name) {
  const [fallback, min, max] = SETTINGS[name], raw = env?.[name];
  const value = typeof raw === 'number' ? raw : typeof raw === 'string' && /^[0-9]{1,15}$/.test(raw) ? Number(raw) : NaN;
  return Number.isInteger(value) && value >= min && value <= max ? value : fallback;
}

// ---- The enrollment protocol (shared with the Mac client; vectors in enroll-vectors.json) ----
// verifier(role, secret) = hex(SHA256("studio-relay/3/" ‖ role ‖ "-secret" ‖ 00 ‖ secret hex ASCII))
export async function verifier(role, secret) {
  return hex(await sha256('studio-relay/3/' + role + '-secret', new Uint8Array([0]), secret));
}
// route = base32lower(SHA256("studio-relay/3/route" ‖ challenge(48))[0..16])
export async function routeFromChallenge(challenge) {
  return base32((await sha256('studio-relay/3/route', challenge)).subarray(0, 16));
}
// SHA256("studio-relay/3/enroll-work" ‖ challenge(48) ‖ work(16) ‖ app_verifier ‖ host_verifier),
// the verifiers as their 64 lowercase hex ASCII characters.
export async function workDigest(challenge, work, appVerifier, hostVerifier) {
  return sha256('studio-relay/3/enroll-work', challenge, work, appVerifier, hostVerifier);
}
// Blocking list entries and data points use the first 16 hex of SHA-256(route id).
export async function routeHash(route) { return hex(await sha256(route)).slice(0, 16); }
async function challengeTag(key, head) {
  const k = await crypto.subtle.importKey('raw', enc.encode(key), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await crypto.subtle.sign('HMAC', k, concat(['studio-relay/3/challenge', head]))).subarray(0, 24);
}
// challenge = be64(unix seconds) ‖ rand(16) ‖ HMAC-SHA256(ENROLL_KEY, "studio-relay/3/challenge" ‖ ts ‖ rand)[0..24]
export async function makeChallenge(key, nowMs, random = crypto.getRandomValues(new Uint8Array(16))) {
  const head = new Uint8Array(24);
  new DataView(head.buffer).setBigUint64(0, BigInt(Math.floor(nowMs / 1000)));
  head.set(random, 8);
  return concat([head, await challengeTag(key, head)]);
}
async function challengeValid(key, challenge, nowMs) {
  const issued = Number(new DataView(challenge.buffer, challenge.byteOffset, 8).getBigUint64(0)) * 1000;
  if (!(issued <= nowMs + CHALLENGE_SKEW_MS && nowMs - issued <= CHALLENGE_SECONDS * 1000)) return false;
  return sameBytes(await challengeTag(key, challenge.subarray(0, 24)), challenge.subarray(24));
}
// Basic credential of a per-route username, or null for anything else (which
// then takes the owner's unchanged path). `secret` is null unless 64 hex.
export function routeCredential(header) {
  if (typeof header !== 'string' || header.length > 512) return null;
  const match = /^Basic ([A-Za-z0-9+/]+={0,2})$/.exec(header);
  if (!match) return null;
  let text;
  try { text = atob(match[1]); } catch { return null; }
  const colon = text.indexOf(':'), user = colon < 0 ? null : ROUTE_USER.exec(text.slice(0, colon));
  if (!user) return null;
  const secret = text.slice(colon + 1);
  return { role: user[1] === 'a' ? 'app' : 'host', route: user[2], secret: HEX64.test(secret) ? secret : null };
}
const V4 = /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/;
function ipv6Groups(text) {
  if (text.length > 45 || !/^[0-9A-Fa-f:.]+$/.test(text)) return null;
  const embedded = /^(.*:)([0-9]+(?:\.[0-9]+){3})$/.exec(text);
  if (embedded) {
    if (!V4.test(embedded[2])) return null;
    const p = embedded[2].split('.').map(Number);
    text = embedded[1] + ((p[0] << 8) | p[1]).toString(16) + ':' + ((p[2] << 8) | p[3]).toString(16);
  }
  const halves = text.split('::');
  if (halves.length > 2) return null;
  const split = s => s === '' ? [] : s.split(':');
  const head = split(halves[0]), tail = halves.length === 2 ? split(halves[1]) : [];
  if (![...head, ...tail].every(g => /^[0-9A-Fa-f]{1,4}$/.test(g))) return null;
  const missing = 8 - head.length - tail.length;
  if (halves.length === 2 ? missing < 1 : missing !== 0) return null;
  return [...head, ...Array(missing).fill('0'), ...tail].map(g => parseInt(g, 16));
}
function isMappedIPv4(groups) {
  return groups.slice(0, 5).every(x => x === 0) && groups[5] === 0xffff;
}
// Rate-limit keys from CF-Connecting-IP: the IPv4 address, or the IPv6 /48
// plus its /32. For Cloudflare's pseudo IPv4, use its preserved native IPv6.
// Missing or unreadable originals share one bucket (fails towards limiting).
export function ipKeys(raw, originalIPv6 = null) {
  if (typeof raw !== 'string') return { ip: 'unknown', v6: null };
  let g;
  if (V4.test(raw)) {
    if (Number(raw.split('.')[0]) < 240) return { ip: '4:' + raw, v6: null };
    g = typeof originalIPv6 === 'string' ? ipv6Groups(originalIPv6) : null;
    if (!g || isMappedIPv4(g)) return { ip: 'unknown', v6: null };
  } else {
    g = ipv6Groups(raw);
    if (!g) return { ip: 'unknown', v6: null };
    if (isMappedIPv4(g)) {
      const v4 = [g[6] >> 8, g[6] & 255, g[7] >> 8, g[7] & 255];
      return v4[0] >= 240 ? { ip: 'unknown', v6: null } : { ip: '4:' + v4.join('.'), v6: null };
    }
  }
  const h = g.map(x => x.toString(16));
  return { ip: '6:' + h.slice(0, 3).join(':') + '::/48', v6: '6:' + h.slice(0, 2).join(':') + '::/32' };
}
// Workers Analytics Engine: event, route hash prefix, bytes, messages. Never
// an address, header or secret. Missing binding: nothing is written.
function point(env, event, hash = '', bytes = 0, messages = 0) {
  try { env?.USAGE?.writeDataPoint({ blobs: [event, hash], doubles: [bytes, messages], indexes: [hash || event] }); } catch {}
}
function reply(status, body = null, headers = {}) {
  const h = { 'Cache-Control': 'no-store', ...headers };
  if (body) h['Content-Type'] = 'application/json';
  return new Response(body ? JSON.stringify(body) : null, { status, headers: h });
}
async function blocked(env, route) {
  const list = env.BLOCKED_ROUTES;
  if (typeof list !== 'string' || !list.trim()) return false;
  return list.toLowerCase().split(/[\s,]+/).includes(await routeHash(route));
}
// On only when ENROLL_ENABLED is exactly "true" and ENROLL_KEY is at least 32
// bytes and unlike every env auth secret. Anything else fails closed.
function enrollKey(env) {
  const key = env.ENROLL_KEY;
  if (env.ENROLL_ENABLED !== 'true' || typeof key !== 'string' || enc.encode(key).length < 32) return null;
  return [env.APP_AUTH, env.HOST_AUTH, env.APP_AUTH_V3, env.HOST_AUTH_V3].includes(key) ? null : key;
}
async function readLimited(request, max) {
  const length = request.headers.get('Content-Length');
  if (length !== null && !(/^[0-9]{1,9}$/.test(length) && Number(length) <= max)) return null;
  const buffer = new Uint8Array(max);
  let size = 0;
  if (request.body) {
    const reader = request.body.getReader();
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (size + value.byteLength > max) {
          await reader.cancel().catch(() => {});
          return null;
        }
        buffer.set(value, size);
        size += value.byteLength;
      }
    } catch {
      return false;
    } finally {
      reader.releaseLock();
    }
  }
  if (length !== null && Number(length) !== size) return false;
  try { return new TextDecoder('utf-8', { fatal: true }).decode(buffer.subarray(0, size)); }
  catch { return false; }
}
const ENROLL_KEYS = 'app_verifier,challenge,client,host_verifier,kind,schema_version,work';
function enrollShape(body) {
  if (!body || typeof body !== 'object' || Array.isArray(body) || Object.keys(body).sort().join() !== ENROLL_KEYS) return null;
  const { app_verifier: app, host_verifier: host } = body;
  if (body.kind !== 'studio_enroll' || body.schema_version !== 1 || typeof body.client !== 'string' ||
      !/^companion\/[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$/.test(body.client) ||
      !HEX64.test(app) || !HEX64.test(host) || app === host) return null;
  const challenge = fromB64url(body.challenge, 48), work = fromB64url(body.work, 16);
  return challenge && work ? { app, host, challenge, work } : null;
}
async function internal(env, name, path, body) {
  return env.RELAY.get(env.RELAY.idFromName(name)).fetch(INTERNAL + path, { method: 'POST', body: JSON.stringify(body) });
}
async function count(env, name, rule) {
  const response = await internal(env, name, '/__counter', rule);
  if (response.status !== 200) throw new Error('counter_unavailable');
  return response.json();
}
// GET /studio/v3/enroll: a stateless challenge. POST: cheapest and stateless
// checks first (nothing is written when one fails), then a read-only look at
// the route, then the per-IP, /32 and daily counters, then the route object's
// /__init. Only a request that can make a new route is counted: a retry of an
// enrollment that already made its route (a Mac's crash retry, or one solved
// challenge replayed from many addresses) answers from the route alone, so it
// can't use up a Mac's hourly allowance or the day's backstop.
async function enroll(request, env, url) {
  const refuse = (reason, status, headers) => { point(env, 'enroll_refused:' + reason); return reply(status, null, headers); };
  const key = enrollKey(env);
  if (!key) return refuse('off', 503, { 'Retry-After': String(OFF_RETRY_SECONDS) });
  if (request.method !== 'GET' && request.method !== 'POST') return refuse('method', 405, { Allow: 'GET, POST' });
  if (url.search) return refuse('shape', 400);
  if (request.headers.has('Origin')) return refuse('origin', 403);
  const now = Date.now(), difficulty = setting(env, 'ENROLL_DIFFICULTY');
  if (request.method === 'GET') {
    const challenge = b64url(await makeChallenge(key, now));
    return reply(200, { challenge, difficulty, expires_in: CHALLENGE_SECONDS, kind: 'studio_enroll_challenge', schema_version: 1 });
  }
  if (!/^application\/json(\s*;\s*charset=utf-8)?$/i.test(request.headers.get('Content-Type') ?? '')) return refuse('type', 415);
  const text = await readLimited(request, ENROLL_BODY_MAX);
  if (text === null) return refuse('size', 413);
  let body = null;
  try { body = text === false ? null : JSON.parse(text); } catch {}
  const shape = enrollShape(body);
  if (!shape) return refuse('shape', 400);
  if (!(await challengeValid(key, shape.challenge, now))) return refuse('challenge', 409);
  if (leadingZeroBits(await workDigest(shape.challenge, shape.work, shape.app, shape.host)) < difficulty) return refuse('work', 409);
  const route = await routeFromChallenge(shape.challenge);
  const ip = ipKeys(request.headers.get('CF-Connecting-IP'), request.headers.get('CF-Connecting-IPv6'));
  const record = { route, app_verifier: shape.app, host_verifier: shape.host };
  const granted = async status => {
    point(env, status === 201 ? 'enroll_ok' : 'enroll_again', await routeHash(route));
    return reply(status, { app_username: 'sr3a-' + route, host_username: 'sr3h-' + route,
                           idle_expiry_days: ROUTE_IDLE_DAYS, kind: 'studio_relay_route', route, schema_version: 1 });
  };
  try {
    // 200: this route exists with these verifiers; 409: with others. Neither
    // is counted. Anything else (404 for no route yet, a storage error, or an
    // older object during a deploy) takes the counted path below unchanged.
    const peek = await internal(env, 'route:' + route, '/__peek', record).catch(() => null);
    if (peek?.status === 200) return await granted(200);
    if (peek?.status === 409) return refuse('exists', 409);
    let result = await count(env, 'enroll-ip:' + ip.ip,
                             { hour: setting(env, 'ENROLL_IP_PER_HOUR'), day: setting(env, 'ENROLL_IP_PER_DAY') });
    if (!result.ok) return refuse('rate_ip', 429, { 'Retry-After': String(result.retry_after) });
    if (ip.v6) {
      result = await count(env, 'enroll-v6-32:' + ip.v6, { hour: 0, day: setting(env, 'ENROLL_V6_32_PER_DAY') });
      if (!result.ok) return refuse('rate_v6', 429, { 'Retry-After': String(result.retry_after) });
    }
    result = await count(env, 'enroll-day:' + utcDay(now), { hour: 0, day: setting(env, 'ENROLL_DAILY_CAP') });
    if (!result.ok) return refuse('cap', 503, { 'Retry-After': untilMidnight(now) });
    if (result.count === setting(env, 'ENROLL_ALERT')) point(env, 'enroll_alert', '', result.count);
    const init = await internal(env, 'route:' + route, '/__init', record);
    if (init.status === 409) return refuse('exists', 409);
    if (init.status !== 200 && init.status !== 201) throw new Error('init_unavailable');
    return await granted(init.status);
  } catch { return refuse('storage', 503, { 'Retry-After': '60' }); }
}
const routeObject = (env, route) => env.RELAY.get(env.RELAY.idFromName('route:' + route));
// GET (route check, 204/401/410) and DELETE (wipe) /studio/v3/route with the
// host's credential and no Upgrade. Cheap checks run before any object.
async function routeEndpoint(request, env, url) {
  if (request.method !== 'GET' && request.method !== 'DELETE') return reply(405, null, { Allow: 'GET, DELETE' });
  if (url.search) return reply(404);
  const user = routeCredential(request.headers.get('Authorization'));
  if (!user || user.role !== 'host' || !user.secret) { point(env, 'admit_401'); return reply(401); }
  if (request.headers.has('Origin')) return reply(403);
  if (request.headers.has('Upgrade')) return reply(400);
  if (await blocked(env, user.route)) { point(env, 'route_blocked', await routeHash(user.route)); return reply(403); }
  return routeObject(env, user.route).fetch(request);
}
// /studio/v3/stream and /studio/v3/host with a per-route username: the
// stateless checks run in the Worker, before any Durable Object.
async function routeStream(request, env, url, user) {
  if (request.method !== 'GET' || url.search) return new Response(null, { status: 404 });
  if (!user.secret || user.role !== (url.pathname === '/studio/v3/stream' ? 'app' : 'host')) {
    point(env, 'admit_401'); return new Response(null, { status: 401 });
  }
  if (!upgradeChecks(request, 'v3')) return new Response(null, { status: 403 });
  if (await blocked(env, user.route)) { point(env, 'route_blocked', await routeHash(user.route)); return new Response(null, { status: 403 }); }
  return routeObject(env, user.route).fetch(request);
}
const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

export class StudioRelay {
  constructor(ctx, env) { this.ctx = ctx; this.env = env; this.waitingApps = 0; this.waitingAppsV3 = 0; }
  // An unused open host compatible with this app, preferring a v2 stream.
  idleHost(sockets, offer, now, mode = 'legacy') {
    let fallback = null;
    for (const s of sockets) {
      const a = s.deserializeAttachment();
      if ((a.mode ?? 'legacy') !== mode || s.readyState !== WebSocket.OPEN || a.role !== 'host' || a.peer || !(a.deadline > now) || !a.offered) continue;
      const protocol = streamProtocol(offer, a.offered);
      if (protocol === V2 || protocol === V3) return s;
      if (protocol && !fallback) fallback = s;
    }
    return fallback;
  }
  async fetch(request) {
    const url = new URL(request.url);
    if (url.origin === INTERNAL && INTERNAL_PATHS.has(url.pathname)) return this.internal(url.pathname, request);
    const user = ROUTE_PATHS.has(url.pathname) ? routeCredential(request.headers.get('Authorization')) : null;
    if (user) return this.routeFetch(request, url, user);
    const check = admission(request, this.env);
    if (check.status) return new Response(null, { status: check.status });
    return this.pair(request, check.role, check.mode ?? 'legacy', null);
  }
  async pair(request, role, mode, route) {
    const offer = modeOffer(request.headers.get('Sec-WebSocket-Protocol'), mode);
    const sockets = this.ctx.getWebSockets();
    const now = Date.now();
    const pending = [];
    for (const socket of sockets) {
      if (socket.readyState !== WebSocket.OPEN) continue;
      const a = socket.deserializeAttachment();
      // Hibernated WebSockets survive a deferred code update, so sockets
      // accepted by an older version of this relay can still be here. They
      // carry no version offer and can never pair: retire them (1012, service
      // restart) so their owners reconnect and negotiate afresh. Otherwise idle
      // old hosts hold the Mac's carrier slots and the host cap until renewal.
      if (this.env.LEGACY_DISABLED === 'true' && (a?.mode ?? 'legacy') === 'legacy') socket.close(1012, 'Pair again');
      else if (!a?.offered) socket.close(1012, 'Service restart');
      else if (a.deadline < now) { pending.push(this.settle(socket)); socket.close(1001, 'Expired'); }
    }
    const hosts = sockets.filter(s => { const a = s.deserializeAttachment(); return s.readyState === WebSocket.OPEN && a?.offered && (a.mode ?? 'legacy') === mode && a.role === 'host' && a.deadline > now; });
    if (role === 'host' && hosts.length >= 8) return new Response(null, { status: 503 });
    if (route && role === 'app') {
      // Per-route daily budget: stored total plus the live sockets' attachments.
      let over;
      try { over = await this.overBudget(now); } catch { return new Response(null, { status: 503 }); }
      if (over) {
        point(this.env, 'budget_refused', await routeHash(route));
        return new Response(null, { status: 429, headers: { 'Retry-After': untilMidnight(now) } });
      }
    }
    let host = role === 'app' ? this.idleHost(hosts, offer, now, mode) : null;
    if (role === 'app' && !host) {
      const waitingKey = mode === 'v3' ? 'waitingAppsV3' : 'waitingApps';
      if (this[waitingKey] >= 8) return new Response(null, { status: 503 });
      this[waitingKey]++;
      try {
        // Wait only for an unused transport, before any application bytes exist.
        // Covers Mac startup/idle carrier renewal without replaying a command.
        for (let attempt = 0; attempt < 20 && !host; attempt++) {
          await new Promise(resolve => setTimeout(resolve, 100));
          host = this.idleHost(this.ctx.getWebSockets(), offer, Date.now(), mode);
        }
      } finally { this[waitingKey]--; }
      if (!host) return new Response(null, { status: 503 });
    }
    const [client, server] = Object.values(new WebSocketPair());
    const id = crypto.randomUUID();
    const other = host ? host.deserializeAttachment() : null;
    // A host socket is accepted as v2 when it offered v2. Its stream window is
    // fixed only when an app pairs with it and is announced in the greeting.
    const protocol = other ? streamProtocol(offer, other.offered) : offer.v3 ? V3 : offer.v2 ? V2 : V1;
    const meta = { id, role, mode, peer: null, offered: offer, protocol, window: WINDOW[V1],
                   bytes: 0, sequence: 0, acked: 0, deadline: now + LIFETIME };
    // Per-route sockets also count their incoming messages; attachments
    // survive hibernation, so the day's budget does too.
    if (route) { meta.route = route; meta.messages = 0; }
    if (other) {
      meta.peer = other.id; other.peer = id;
      meta.window = other.window = WINDOW[protocol];
      other.deadline = meta.deadline;
      // A new app cannot reuse the host after it has been claimed, even if its
      // upgrade or first message fails. Both sockets are then retired.
      host.serializeAttachment(other);
    }
    this.ctx.acceptWebSocket(server);
    server.serializeAttachment(meta);
    if (host) {
      // Old hosts only understand 'paired', which keeps the v1 window.
      try { host.send(protocol === V3 ? 'paired-auth-v3' : protocol === V2 ? 'paired-v2' : 'paired'); }
      catch { server.close(1011); host.close(1011); }
    }
    if (pending.some(Boolean)) await Promise.all(pending);
    return new Response(null, { status: 101, webSocket: client, headers: { 'Sec-WebSocket-Protocol': protocol } });
  }
  peer(socket) {
    const id = socket.deserializeAttachment().peer;
    return id ? this.ctx.getWebSockets().find(s => s.deserializeAttachment().id === id) : null;
  }
  webSocketMessage(socket, message) {
    if (this.env.LEGACY_DISABLED === 'true' && (socket.deserializeAttachment()?.mode ?? 'legacy') === 'legacy') {
      this.webSocketClose(socket); socket.close(1012, 'Pair again'); return;
    }
    const meta = socket.deserializeAttachment();
    const peer = this.peer(socket);
    if (!(message instanceof ArrayBuffer) || message.byteLength < 5 || message.byteLength > MAX_MESSAGE ||
        !peer || meta.deadline < Date.now()) { return this.retire(socket, peer); }
    const view = new DataView(message), kind = view.getUint8(0), sequence = view.getUint32(1);
    if (kind === 0) {
      // Written so a missing counter or window fails closed (NaN comparisons).
      if (message.byteLength === 5 || !sequence || sequence !== meta.sequence + 1 ||
          !(sequence - meta.acked <= meta.window) ||
          meta.bytes + message.byteLength > MAX_STREAM_BYTES) { return this.retire(socket, peer); }
      meta.bytes += message.byteLength; meta.sequence = sequence;
      if (meta.route) meta.messages = (meta.messages ?? 0) + 1;
      socket.serializeAttachment(meta);
    } else if (kind === 1) {
      // Per-frame acknowledgements, strictly in order, never ahead of data sent.
      const other = peer.deserializeAttachment();
      if (message.byteLength !== 5 || !sequence || sequence !== other.acked + 1 || sequence > other.sequence) {
        return this.retire(socket, peer);
      }
      other.acked = sequence; peer.serializeAttachment(other);
      if (meta.route) { meta.messages = (meta.messages ?? 0) + 1; socket.serializeAttachment(meta); }
    } else { return this.retire(socket, peer); }
    // REL002: accepted data/ACK activity renews an existing non-reusable pair.
    // Re-read after ACK changes; byte/window/sequence rules stay unchanged.
    const deadline = Date.now() + LIFETIME;
    for (const endpoint of [socket, peer]) {
      const current = endpoint.deserializeAttachment();
      current.deadline = deadline; endpoint.serializeAttachment(current);
    }
    try { peer.send(message); } catch { return this.retire(socket, peer); }
    if (meta.route && meta.messages % BUDGET_EVERY === 0) return this.budgetCheck(socket, peer, meta.route);
  }
  retire(socket, peer) {
    const pending = [this.settle(socket), peer && this.settle(peer)].filter(Boolean);
    socket.close(1008, 'Stream closed'); if (peer) peer.close(1008, 'Stream closed');
    return pending.length ? Promise.all(pending) : undefined;
  }

  webSocketClose(socket) {
    const peer = this.peer(socket);
    const pending = [this.settle(socket), peer && this.settle(peer)].filter(Boolean);
    if (peer) peer.close(1001, 'Peer closed');
    return pending.length ? Promise.all(pending) : undefined;
  }
  webSocketError(socket) {
    const peer = this.peer(socket);
    const pending = [this.settle(socket), peer && this.settle(peer)].filter(Boolean);
    if (peer) peer.close(1011, 'Peer closed'); socket.close(1011);
    return pending.length ? Promise.all(pending) : undefined;
  }

  // ---- Per-route mode only. Owner objects never reach anything below. ----
  async routeRecord() {
    if (this.route === undefined) this.route = (await this.ctx.storage.get('route')) ?? null;
    return this.route;
  }
  async routeFetch(request, url, user) {
    const path = url.pathname, expected = path === '/studio/v3/stream' ? 'app' : 'host';
    if (url.search) return new Response(null, { status: 404 });
    if (!user.secret || user.role !== expected) { point(this.env, 'admit_401'); return new Response(null, { status: 401 }); }
    let record;
    // A storage error is 503, never 410, so a relay hiccup never makes Macs enroll again.
    try { record = await this.routeRecord(); } catch { return new Response(null, { status: 503 }); }
    // An unknown route answers 410 and writes nothing.
    if (!record) { point(this.env, 'admit_410'); return reply(410); }
    // Isolation: this object admits only its own route's credentials.
    if (record.route !== user.route || record.state !== 'active' ||
        !sameText(await verifier(user.role, user.secret), record[user.role + '_verifier'])) {
      point(this.env, 'admit_401', await routeHash(user.route)); return new Response(null, { status: 401 });
    }
    if (path === '/studio/v3/route') {
      if (request.headers.has('Origin') || request.headers.has('Upgrade')) return reply(400);
      if (request.method === 'GET') return reply(204);
      if (request.method !== 'DELETE') return reply(405, null, { Allow: 'GET, DELETE' });
      try { await this.wipe(1001, 'Route removed'); } catch { return reply(503); }
      point(this.env, 'route_deleted', await routeHash(user.route));
      return reply(204);
    }
    if (request.method !== 'GET') return new Response(null, { status: 404 });
    if (!upgradeChecks(request, 'v3')) return new Response(null, { status: 403 });
    if (user.role === 'host') {
      try { await this.touchHost(record, Date.now()); } catch { return new Response(null, { status: 503 }); }
    }
    return this.pair(request, user.role, 'v3', record.route);
  }
  // last_host_ms is persisted at most once a day, and the idle alarm re-armed then.
  async touchHost(record, now) {
    if (now - (record.last_host_ms || 0) < DAY_MS) return;
    const next = { ...record, last_host_ms: now };
    await this.ctx.storage.put('route', next);
    this.route = next;
    await this.ctx.storage.setAlarm(now + ROUTE_IDLE_MS);
  }
  async wipe(code, reason) {
    for (const s of this.ctx.getWebSockets()) { try { s.close(code, reason); } catch {} }
    this.route = null;
    await this.ctx.storage.deleteAlarm();
    await this.ctx.storage.deleteAll();
    this.route = null;
  }
  async internal(path, request) {
    let body;
    try { body = await request.json(); } catch { return json(400, {}); }
    const now = Date.now();
    try {
      return path === '/__counter' ? await this.counter(body, now) : await this.init(body, now, path === '/__init');
    } catch { return json(503, {}); }
  }
  // Writes `route` only if absent; the same verifiers again answer 200 (an
  // idempotent retry after a crash), other verifiers 409. With `create` false
  // (/__peek) it only reads: 404 when there is no route yet.
  async init(body, now, create) {
    if (!body || !ROUTE_ID.test(body.route) || !HEX64.test(body.app_verifier) || !HEX64.test(body.host_verifier)) return json(400, {});
    const existing = await this.routeRecord();
    if (existing) {
      const same = existing.route === body.route && sameText(existing.app_verifier, body.app_verifier) &&
                   sameText(existing.host_verifier, body.host_verifier);
      return json(same ? 200 : 409, {});
    }
    if (!create) return json(404, {});
    const record = { schema: 1, route: body.route, app_verifier: body.app_verifier, host_verifier: body.host_verifier,
                     created_ms: now, last_host_ms: 0, state: 'active' };
    await this.ctx.storage.put('route', record);
    this.route = record;
    return json(201, {});
  }
  // One enrollment counter (per IP, per IPv6 /32, or per UTC day). It keeps a
  // count since its first entry plus the last hour's times, and an alarm 24 h
  // after the first entry deletes it. A refused attempt writes nothing.
  async counter(rule, now) {
    const storage = this.ctx.storage, hourMax = rule?.hour | 0, dayMax = rule?.day | 0;
    let state = await storage.get('counter');
    if (state && !(now < state.first_ms + DAY_MS)) { await storage.deleteAll(); state = undefined; }
    const first = !state;
    state ??= { schema: 1, first_ms: now, count: 0, hour: [] };
    const hour = state.hour.filter(t => now - t < HOUR_MS);
    const wait = until => ({ ok: false, retry_after: Math.max(1, Math.ceil((until - now) / 1000)) });
    if (state.count >= dayMax) return json(200, wait(state.first_ms + DAY_MS));
    if (hourMax && hour.length >= hourMax) return json(200, wait(hour[0] + HOUR_MS));
    state.count++;
    state.hour = hourMax ? [...hour, now] : [];
    await storage.put('counter', state);
    if (first) await storage.setAlarm(state.first_ms + DAY_MS);
    return json(200, { ok: true, count: state.count });
  }
  // Route objects: delete the route 400 days after the last host connection.
  // Counter objects (no route record): delete everything.
  async alarm() {
    const storage = this.ctx.storage, record = await storage.get('route');
    if (!record) { await storage.deleteAll(); return; }
    if (!record.last_host_ms) return;
    const due = record.last_host_ms + ROUTE_IDLE_MS;
    if (Date.now() < due) { await storage.setAlarm(due); return; }
    await this.wipe(1001, 'Route expired');
    point(this.env, 'route_expired', await routeHash(record.route));
  }
  // A live stream counts in full toward today; when it closes, its totals are
  // added to the UTC day it closes on. So the budget can't be dodged by
  // hibernation (attachments survive it) or by keeping a stream open.
  async overBudget(now) {
    await this.usageWrites;              // settled sockets are in the stored total, not in the live sum
    const stored = await this.ctx.storage.get('usage:' + utcDay(now));
    let bytes = stored?.bytes ?? 0, messages = stored?.messages ?? 0;
    for (const s of this.ctx.getWebSockets()) {
      const a = s.deserializeAttachment();
      if (a?.route && !a.settled) { bytes += a.bytes ?? 0; messages += a.messages ?? 0; }
    }
    return bytes >= setting(this.env, 'ROUTE_DAILY_BYTES') || messages >= setting(this.env, 'ROUTE_DAILY_MESSAGES');
  }
  async budgetCheck(socket, peer, route) {
    let over;
    try { over = await this.overBudget(Date.now()); } catch { return; }
    if (!over || socket.readyState !== WebSocket.OPEN) return;
    const retired = this.retire(socket, peer);
    point(this.env, 'budget_retired', await routeHash(route));
    return retired;
  }
  // A closing per-route socket adds its bytes and messages to the day's
  // stored total once (marked in its attachment). Owner sockets: nothing.
  settle(socket) {
    const a = socket?.deserializeAttachment?.();
    if (!a?.route || a.settled) return null;
    a.settled = true;
    socket.serializeAttachment(a);
    return this.addUsage(a.route, a.bytes ?? 0, a.messages ?? 0);
  }
  // Written only when something was relayed (idle carriers close every few
  // minutes). Writes are chained, so two sockets closing in one event (a
  // retired pair) never read the same old total.
  addUsage(route, bytes, messages) {
    if (!(bytes > 0) && !(messages > 0)) return null;
    const write = () => this.writeUsage(route, bytes, messages);
    this.usageWrites = (this.usageWrites ?? Promise.resolve()).then(write, write);
    return this.usageWrites;
  }
  async writeUsage(route, bytes, messages) {
    try {
      if (!(await this.routeRecord())) return;
      const storage = this.ctx.storage, now = Date.now(), key = 'usage:' + utcDay(now);
      const current = await storage.get(key);
      await storage.put(key, { bytes: (current?.bytes ?? 0) + bytes, messages: (current?.messages ?? 0) + messages });
      if (!current) {
        // The day's first write prunes usage keys older than 2 days.
        const oldest = 'usage:' + utcDay(now - 2 * DAY_MS);
        const old = [...(await storage.list({ prefix: 'usage:' })).keys()].filter(k => k < oldest);
        if (old.length) await storage.delete(old);
      }
      point(this.env, 'stream_closed', await routeHash(route), bytes, messages);
    } catch {}
  }
}
export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === '/studio/v3/enroll') return enroll(request, env, url);
    if (url.pathname === '/studio/v3/route') return routeEndpoint(request, env, url);
    if (url.pathname === '/studio/v3/stream' || url.pathname === '/studio/v3/host') {
      const user = routeCredential(request.headers.get('Authorization'));
      if (user) return routeStream(request, env, url, user);
    }
    // Everything else: the owner's path, unchanged.
    const check = admission(request, env);
    if (check.status) return new Response(null, { status: check.status });
    // Exactly one owner route per mode; clients cannot choose another owner.
    return env.RELAY.get(env.RELAY.idFromName(check.mode === 'v3' ? 'studio-owner-prototype-v3' : 'studio-owner-prototype-v1')).fetch(request);
  }
};
