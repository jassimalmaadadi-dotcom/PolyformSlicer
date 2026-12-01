import test from 'node:test';
import assert from 'node:assert/strict';
import {pathToFileURL} from 'node:url';
import {webcrypto} from 'node:crypto';
const {StudioRelay}=await import(process.env.REL002_WORKER ? pathToFileURL(process.env.REL002_WORKER) : new URL('./worker.mjs', import.meta.url));
if(!globalThis.crypto)globalThis.crypto=webcrypto;
globalThis.WebSocket={OPEN:1};
globalThis.Response=class{constructor(body,init={}){Object.assign(this,init);this.headers=new Headers(init.headers)}};
function socket(){return{meta:{},closed:false,readyState:1,received:[],serializeAttachment(x){this.meta=structuredClone(x)},deserializeAttachment(){return structuredClone(this.meta)},send(x){this.received.push(x)},close(){this.closed=true;this.readyState=2}}}
globalThis.WebSocketPair=class{constructor(){this[0]={};this[1]=socket()}};
const env={APP_AUTH:'a'.repeat(90),HOST_AUTH:'h'.repeat(90),APP_AUTH_V3:'m'.repeat(90),HOST_AUTH_V3:'n'.repeat(90)};
const versions=['studio-stream-v1','studio-stream-v2','studio-stream-auth-v3'];
async function pair(protocol){const sockets=[];const relay=new StudioRelay({getWebSockets:()=>sockets,acceptWebSocket:s=>sockets.push(s)},env);for(const role of ['host','app']){const modern=protocol===versions[2];const path='/studio/'+(modern?'v3':'v1')+'/'+(role==='host'?'host':'stream');const response=await relay.fetch(new Request('https://relay.example'+path,{headers:{Authorization:env[(role==='host'?'HOST_AUTH':'APP_AUTH')+(modern?'_V3':'')],Upgrade:'websocket','Sec-WebSocket-Protocol':protocol}}));assert.equal(response.status,101)}return{relay,host:sockets[0],app:sockets[1]}}
function frame(kind,seq){const b=new Uint8Array(kind===0?6:5);b[0]=kind;new DataView(b.buffer).setUint32(1,seq);if(kind===0)b[5]=42;return b.buffer}
for(const version of versions){
 test('REL002 active31min '+version,async()=>{const old=Date.now;let now=1700000000000;Date.now=()=>now;try{const{relay,host,app}=await pair(version);for(let i=1;i<=62;i++){now+=30000;for(const[from,to]of[[app,host],[host,app]]){relay.webSocketMessage(from,frame(0,i));relay.webSocketMessage(to,frame(1,i));assert.equal(from.closed,false,'active retired at '+i*30+'s')}}assert.equal(app.meta.sequence,62);assert.equal(host.meta.sequence,62)}finally{Date.now=old}});
 test('REL002 idle31min rejects '+version,async()=>{const old=Date.now;let now=1700000000000;Date.now=()=>now;try{const{relay,host,app}=await pair(version);now+=1860000;relay.webSocketMessage(app,frame(0,1));assert.equal(app.closed,true);assert.equal(host.closed,true);assert.equal(host.received.length,1)}finally{Date.now=old}});
}
test('REL002 renewal retains byte/replay/invalid-progress boundaries for all versions',async()=>{const old=Date.now;let now=1700000000000;Date.now=()=>now;try{for(const version of versions){for(const side of ['app','host']){const p=await pair(version);p[side].meta.bytes=2*1024*1024*1024-5;p.relay.webSocketMessage(p[side],frame(0,1));assert.equal(p.app.closed,true);assert.equal(p.host.closed,true)}for(const bad of [frame(1,1),'text',new ArrayBuffer(65537)]){const p=await pair(version);const deadline=p.app.meta.deadline;now+=60000;p.relay.webSocketMessage(p.app,bad);assert.equal(p.app.closed,true);assert.equal(p.host.closed,true);assert.equal(p.app.meta.deadline,deadline)}const p=await pair(version);p.relay.webSocketMessage(p.app,frame(0,1));p.relay.webSocketMessage(p.host,frame(1,1));const deadline=p.app.meta.deadline;now+=60000;p.relay.webSocketMessage(p.app,frame(0,1));assert.equal(p.app.closed,true);assert.equal(p.host.closed,true);assert.equal(p.app.meta.deadline,deadline)}}finally{Date.now=old}});
