// Test-only Workers stand-ins for route mode: a Durable Object namespace whose
// objects keep async in-memory storage, alarms and hibernatable sockets, and
// an enrollment client that mirrors the Mac's. No network, no disk. The relay
// logic itself is imported unchanged from worker.mjs.
import { createHash, createHmac, webcrypto } from 'node:crypto';
import worker, { StudioRelay, leadingZeroBits, b64url, fromB64url } from './worker.mjs';
if (!globalThis.crypto) globalThis.crypto = webcrypto;

export const WS = { OPEN: 1, CLOSING: 2, CLOSED: 3 };
export function standInSocket() {
  return { meta: {}, readyState: WS.OPEN, received: [], closed: false, code: null,
    deserializeAttachment() { return structuredClone(this.meta); },
    serializeAttachment(x) { this.meta = structuredClone(x); },
    send(x) { if (this.readyState !== WS.OPEN) throw new Error('socket closed'); this.received.push(x); },
    close(code, reason) { if (this.readyState === WS.OPEN) { this.readyState = WS.CLOSING; this.closed = true; this.code = code; this.reason = reason; } } };
}
// Response keeps its body so tests can read JSON; status 101 is allowed.
export class StandInResponse {
  constructor(body = null, init = {}) { this.body = body; this.status = init.status ?? 200; this.webSocket = init.webSocket; this.headers = new Headers(init.headers); }
  async json() { return JSON.parse(this.body); }
  async text() { return this.body ?? ''; }
}
export function installGlobals({ socket = standInSocket } = {}) {
  globalThis.WebSocket = WS;
  globalThis.Response = StandInResponse;
  globalThis.WebSocketPair = class { constructor() { this[0] = { client: true }; this[1] = socket(); } };
}

// Durable Object storage (KV API subset the relay uses) with an operation log
// and a switch that makes every call fail like an unavailable storage layer.
export class MemoryStorage {
  constructor() { this.data = new Map(); this.alarm = null; this.ops = []; this.failing = false; }
  use(op) { this.ops.push(op); if (this.failing) throw new Error('storage unavailable'); }
  async get(key) { this.use('get'); return structuredClone(this.data.get(key)); }
  async put(key, value) { this.use('put'); this.data.set(key, structuredClone(value)); }
  async delete(keys) { this.use('delete'); for (const k of [].concat(keys)) this.data.delete(k); }
  async list({ prefix = '' } = {}) {
    this.use('list');
    return new Map([...this.data].filter(([k]) => k.startsWith(prefix)).sort(([a], [b]) => (a < b ? -1 : 1)).map(([k, v]) => [k, structuredClone(v)]));
  }
  async deleteAll() { this.use('deleteAll'); this.data.clear(); }
  async setAlarm(ms) { this.use('setAlarm'); this.alarm = ms; }
  async getAlarm() { this.use('getAlarm'); return this.alarm; }
  async deleteAlarm() { this.use('deleteAlarm'); this.alarm = null; }
  writes() { return this.ops.filter(op => !['get', 'list', 'getAlarm'].includes(op)); }
}
class ObjectState {
  constructor(name, namespace) { this.name = name; this.namespace = namespace; this.storage = new MemoryStorage(); this.sockets = []; this.relay = null; }
  // A fresh StudioRelay after hibernation: memory is gone, storage and socket attachments stay.
  instance() {
    if (!this.relay) {
      const ctx = { storage: this.storage, id: { name: this.name },
        getWebSockets: () => this.sockets.filter(s => s.readyState !== WS.CLOSED),
        acceptWebSocket: s => { s.object = this; this.sockets.push(s); this.namespace.accepted.push(s); } };
      this.relay = new StudioRelay(ctx, this.namespace.env);
    }
    return this.relay;
  }
}
export class Namespace {
  constructor(env) { this.env = env; this.objects = new Map(); this.names = []; this.accepted = []; }
  idFromName(name) { this.names.push(name); return { name, toString: () => name }; }
  get(id) {
    const state = this.state(id.name);
    return { fetch: (input, init) => state.instance().fetch(input instanceof Request ? input : new Request(input, init)) };
  }
  state(name) {
    let state = this.objects.get(name);
    if (!state) { state = new ObjectState(name, this); this.objects.set(name, state); }
    return state;
  }
  hibernate() { for (const state of this.objects.values()) state.relay = null; }
  async runAlarms(now) {
    for (const state of this.objects.values()) {
      if (state.storage.alarm !== null && state.storage.alarm <= now) { state.storage.alarm = null; await state.instance().alarm(); }
    }
  }
}
// The handler for a socket's object, as the runtime would call it.
export const deliver = (socket, message) => socket.object.instance().webSocketMessage(socket, message);
export const hangUp = socket => { socket.readyState = WS.CLOSED; return socket.object.instance().webSocketClose(socket, 1000, '', true); };

export function makeEnv(extra = {}) {
  const env = { ENROLL_ENABLED: 'true', ENROLL_KEY: 'k'.repeat(64), ENROLL_DIFFICULTY: '16', ...extra };
  env.USAGE = { points: [], writeDataPoint(p) { this.points.push(structuredClone(p)); } };
  env.RELAY = new Namespace(env);
  return env;
}
export const basic = (user, secret) => 'Basic ' + Buffer.from(user + ':' + secret).toString('base64');
export function frame(kind, seq, payload = [seq & 255]) {
  const b = new Uint8Array(5 + (kind === 0 ? payload.length : 0)); b[0] = kind;
  new DataView(b.buffer).setUint32(1, seq); if (kind === 0) b.set(payload, 5); return b.buffer;
}

// ---- Reference enrollment client (what CompanionRelayEnrollment.swift does), using node:crypto ----
export const nodeVerifier = (role, secret) => createHash('sha256').update('studio-relay/3/' + role + '-secret').update(Buffer.from([0])).update(secret).digest('hex');
export function solveWork(challenge, app, host, difficulty) {
  const work = Buffer.alloc(16);
  for (let i = 0; ; i++) {
    work.writeUInt32BE(i, 12);
    const digest = createHash('sha256').update('studio-relay/3/enroll-work').update(challenge).update(work).update(app).update(host).digest();
    if (leadingZeroBits(digest) >= difficulty) return new Uint8Array(work);
  }
}
export function nodeChallengeValid(key, challenge) {
  const tag = createHmac('sha256', key).update('studio-relay/3/challenge').update(challenge.subarray(0, 24)).digest().subarray(0, 24);
  return Buffer.compare(tag, Buffer.from(challenge.subarray(24))) === 0;
}
let counter = 0;
export function secrets() {
  counter++;
  const make = tag => createHash('sha256').update('synthetic-test-secret-' + tag + '-' + counter + '-' + process.pid).digest('hex');
  return { app: make('app'), host: make('host') };
}
export function enrollRequest(body, { ip = '192.0.2.10', headers = {}, method = 'POST', raw = null } = {}) {
  return new Request('https://relay.example/studio/v3/enroll', { method, body: raw ?? JSON.stringify(body),
    headers: { 'Content-Type': 'application/json', 'CF-Connecting-IP': ip, ...headers } });
}
export async function challengeFor(env, ip = '192.0.2.10') {
  const response = await worker.fetch(new Request('https://relay.example/studio/v3/enroll', { headers: { 'CF-Connecting-IP': ip } }), env);
  const body = await response.json();
  return { body, bytes: fromB64url(body.challenge, 48) };
}
// Full client flow: GET a challenge, make secrets, solve, POST.
export async function enrollBody(env, { ip, s = secrets() } = {}) {
  const { body, bytes } = await challengeFor(env, ip);
  const app_verifier = nodeVerifier('app', s.app), host_verifier = nodeVerifier('host', s.host);
  const work = solveWork(bytes, app_verifier, host_verifier, body.difficulty);
  return { s, request: { app_verifier, challenge: body.challenge, client: 'companion/1.1.0', host_verifier,
                         kind: 'studio_enroll', schema_version: 1, work: b64url(work) } };
}
export async function enroll(env, options = {}) {
  const { s, request } = await enrollBody(env, options);
  const response = await worker.fetch(enrollRequest(request, options), env);
  return { response, s, request, body: response.status < 300 ? await response.json() : null };
}
export function streamRequest(role, username, secret, extra = {}) {
  return new Request('https://relay.example/studio/v3/' + (role === 'app' ? 'stream' : 'host'),
    { headers: { Authorization: basic(username, secret), Upgrade: 'websocket', 'Sec-WebSocket-Protocol': 'studio-stream-auth-v3', ...extra } });
}
export async function connect(env, role, route, secret, extra = {}) {
  const response = await worker.fetch(streamRequest(role, (role === 'app' ? 'sr3a-' : 'sr3h-') + route, secret, extra), env);
  return { response, socket: response.status === 101 ? env.RELAY.accepted.at(-1) : null };
}
export function routeRequest(method, route, secret, extra = {}, role = 'h') {
  return new Request('https://relay.example/studio/v3/route', { method, headers: { Authorization: basic('sr3' + role + '-' + route, secret), ...extra } });
}
// Run fn with a fake wall clock; setTimeout runs at once (the app wait loop).
export async function withClock(start, fn) {
  const saved = { now: Date.now, setTimeout: globalThis.setTimeout };
  let now = start;
  Date.now = () => now;
  globalThis.setTimeout = f => saved.setTimeout(f, 0);
  try { return await fn({ advance: ms => { now += ms; return now; }, get now() { return now; } }); }
  finally { Date.now = saved.now; globalThis.setTimeout = saved.setTimeout; }
}
