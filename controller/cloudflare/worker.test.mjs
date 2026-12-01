import test from 'node:test';
import assert from 'node:assert/strict';
import { admission, authorized, offered, streamProtocol, StudioRelay } from './worker.mjs';
const APP_AUTH = 'Basic ' + Buffer.from('synthetic-app-0001:'+'a'.repeat(64)).toString('base64');
const HOST_AUTH = 'Basic ' + Buffer.from('synthetic-host-0001:'+'b'.repeat(64)).toString('base64');
const env = {APP_AUTH,HOST_AUTH};
function request(path='/studio/v1/stream',auth=APP_AUTH,extra={}) {
 return new Request('https://relay.example'+path,{headers:{Authorization:auth,Upgrade:'websocket','Sec-WebSocket-Protocol':'studio-stream-v1',...extra}});
}
test('separate role credentials, exact path, no browser and no query',()=>{
 assert.deepEqual(admission(request(),env),{role:'app'});
 assert.deepEqual(admission(request('/studio/v1/host',HOST_AUTH),env),{role:'host'});
 for (const req of [request('/studio/v1/stream',HOST_AUTH),request('/studio/v1/host',APP_AUTH),request('/studio/v1/stream','wrong')]) assert.equal(admission(req,env).status,401);
 assert.equal(admission(request('/studio/v1/stream?secret=x'),env).status,404);
 assert.equal(admission(request('/studio/v1/stream',APP_AUTH,{Origin:'https://evil.example'}),env).status,403);
 assert.equal(authorized('',undefined),false);
});
function socket(meta){return {meta,received:[],closed:false,deserializeAttachment(){return structuredClone(this.meta)},serializeAttachment(m){this.meta=structuredClone(m)},send(x){this.received.push(x)},close(code){this.closed=true;this.closeCode??=code;if(this.readyState!==undefined)this.readyState=WebSocket.CLOSING}}}
function frame(kind,seq,payload=[]) {let data=new Uint8Array(5+payload.length);data[0]=kind;new DataView(data.buffer).setUint32(1,seq);data.set(payload,5);return data.buffer;}
function setup(window=1){const a=socket({id:'a',peer:'h',sequence:0,acked:0,window,bytes:0,deadline:Date.now()+1000});const h=socket({id:'h',peer:'a',sequence:0,acked:0,window,bytes:0,deadline:Date.now()+1000});return {a,h,relay:new StudioRelay({getWebSockets:()=>[a,h]},env)}}
test('one outstanding frame bounds buffering until peer ACK',()=>{
 const {a,h,relay}=setup();relay.webSocketMessage(a,frame(0,1,[1]));assert.equal(h.received.length,1);assert.equal(a.meta.sequence-a.meta.acked,1);
 relay.webSocketMessage(h,frame(1,1));assert.equal(a.meta.sequence-a.meta.acked,0);assert.equal(a.received.length,1);
 relay.webSocketMessage(a,frame(0,2,[2]));assert.equal(h.received.length,2);
 relay.webSocketMessage(a,frame(0,3,[3]));assert.equal(h.received.length,2);assert.equal(a.closed,true);assert.equal(h.closed,true);
});
test('forged ACK, text, oversized and expired frames retire both peers',()=>{
 for(const invalid of [frame(1,2),'text',new ArrayBuffer(65537),frame(0,0,[1])]) {const {a,h,relay}=setup();relay.webSocketMessage(a,invalid);assert.equal(a.closed,true);assert.equal(h.closed,true);}
 const {a,h,relay}=setup();a.meta.deadline=0;relay.webSocketMessage(a,frame(0,1,[1]));assert.equal(a.closed,true);assert.equal(h.closed,true);
});
test('peer closure closes old stream rather than re-pairing',()=>{
 const {a,h,relay}=setup();relay.webSocketClose(a);assert.equal(h.closed,true);assert.equal(h.meta.peer,'a');
});
test('supports the app package ceiling with overhead and retains a hard stream budget',()=>{
 const {a,h,relay}=setup();a.meta.bytes=1024*1024*1024;relay.webSocketMessage(a,frame(0,1,[1]));assert.equal(h.received.length,1);assert.equal(a.closed,false);
 relay.webSocketMessage(h,frame(1,1));a.meta.bytes=2*1024*1024*1024-5;
 relay.webSocketMessage(a,frame(0,2,[1]));assert.equal(a.closed,true);assert.equal(h.closed,true);
});

const V1='studio-stream-v1', V2='studio-stream-v2', BOTH='studio-stream-v2, studio-stream-v1';
test('protocol offers: exact v1 or a list of known versions, anything else is 403',()=>{
 for (const [header,offer] of [[V1,{v1:true,v2:false}],[BOTH,{v1:true,v2:true}],['studio-stream-v1,studio-stream-v2',{v1:true,v2:true}],
     ['studio-stream-v2 ,  studio-stream-v1',{v1:true,v2:true}],[V2,{v1:false,v2:true}]]) {
  assert.deepEqual(offered(header),offer,header);
  assert.deepEqual(admission(request('/studio/v1/stream',APP_AUTH,{'Sec-WebSocket-Protocol':header}),env),{role:'app'},header);
  assert.deepEqual(admission(request('/studio/v1/host',HOST_AUTH,{'Sec-WebSocket-Protocol':header}),env),{role:'host'},header);
 }
 for (const header of ['','studio-stream-v3','STUDIO-STREAM-V1','studio-stream-v1;q=1','studio-stream-v1,','studio-stream-v1, ',',studio-stream-v1',
     'studio-stream-v1, studio-stream-v3','studio-stream-v1, studio-stream-v1','studio-stream-v2, studio-stream-v1, studio-stream-v1',
     'studio-stream-v1 studio-stream-v2','studio-stream-v1,,studio-stream-v2','x-studio-stream-v1']) {
  assert.equal(offered(header),null,header);
  assert.equal(admission(request('/studio/v1/stream',APP_AUTH,{'Sec-WebSocket-Protocol':header}),env).status,403,header);
  assert.equal(admission(request('/studio/v1/host',HOST_AUTH,{'Sec-WebSocket-Protocol':header}),env).status,403,header);
 }
 const missing=new Request('https://relay.example/studio/v1/stream',{headers:{Authorization:APP_AUTH,Upgrade:'websocket'}});
 assert.equal(admission(missing,env).status,403);
 assert.equal(offered(undefined),null);assert.equal(offered(null),null);
 assert.equal(streamProtocol({v1:true,v2:true},{v1:true,v2:true}),V2);
 assert.equal(streamProtocol({v1:true,v2:true},{v1:true,v2:false}),V1);
 assert.equal(streamProtocol({v1:true,v2:false},{v1:true,v2:true}),V1);
 assert.equal(streamProtocol({v1:false,v2:true},{v1:true,v2:false}),null);
 assert.equal(streamProtocol({v1:true,v2:false},{v1:false,v2:true}),null);
});
// Minimal stand-ins for the Workers runtime pieces fetch() uses.
function runtime(){
 const sockets=[];
 const ctx={getWebSockets:()=>sockets,acceptWebSocket(s){sockets.push(s)}};
 return {sockets,relay:new StudioRelay(ctx,env)};
}
async function withWorkersGlobals(fn){
 const saved={Response:globalThis.Response,WebSocketPair:globalThis.WebSocketPair};
 globalThis.Response=class{constructor(body,init={}){this.status=init.status??200;this.webSocket=init.webSocket;this.headers=new Headers(init.headers)}};
 globalThis.WebSocketPair=class{constructor(){this[0]={client:true};this[1]={...socket({}),readyState:WebSocket.OPEN}}};
 try{return await fn()}finally{globalThis.Response=saved.Response;if(saved.WebSocketPair===undefined)delete globalThis.WebSocketPair;else globalThis.WebSocketPair=saved.WebSocketPair}
}
async function open(relay,sockets,role,header){
 const path=role==='app'?'/studio/v1/stream':'/studio/v1/host';
 const response=await relay.fetch(request(path,role==='app'?APP_AUTH:HOST_AUTH,{'Sec-WebSocket-Protocol':header}));
 return {response,socket:response.status===101?sockets.at(-1):null};
}
async function pair(hostHeader,appHeader){
 return withWorkersGlobals(async()=>{
  const {sockets,relay}=runtime();
  const host=await open(relay,sockets,'host',hostHeader);
  const app=await open(relay,sockets,'app',appHeader);
  return {relay,host,app};
 });
}
function data(relay,from,seq){relay.webSocketMessage(from,frame(0,seq,[seq&255]))}
function ack(relay,from,seq){relay.webSocketMessage(from,frame(1,seq))}
test('v1-only host and app are unchanged: v1 subprotocol, paired greeting, one outstanding frame',async()=>{
 const {relay,host,app}=await pair(V1,V1);
 assert.equal(host.response.status,101);assert.equal(host.response.headers.get('Sec-WebSocket-Protocol'),V1);
 assert.equal(app.response.status,101);assert.equal(app.response.headers.get('Sec-WebSocket-Protocol'),V1);
 assert.deepEqual(host.socket.received,['paired']);
 assert.equal(host.socket.meta.window,1);assert.equal(app.socket.meta.window,1);
 assert.equal(host.socket.meta.peer,app.socket.meta.id);assert.equal(app.socket.meta.peer,host.socket.meta.id);
 data(relay,app.socket,1);assert.equal(host.socket.received.length,2);
 ack(relay,host.socket,1);assert.equal(app.socket.received.length,1);
 data(relay,host.socket,1);data(relay,app.socket,2);assert.equal(app.socket.closed,false);
 data(relay,app.socket,3);assert.equal(app.socket.closed,true);assert.equal(host.socket.closed,true);
});
test('v2 host and v2 app negotiate paired-v2 and an eight-frame window in each direction',async()=>{
 const {relay,host,app}=await pair(BOTH,BOTH);
 assert.equal(host.response.headers.get('Sec-WebSocket-Protocol'),V2);
 assert.equal(app.response.headers.get('Sec-WebSocket-Protocol'),V2);
 assert.deepEqual(host.socket.received,['paired-v2']);
 assert.equal(host.socket.meta.window,8);assert.equal(app.socket.meta.window,8);
 for(let seq=1;seq<=8;seq++){data(relay,app.socket,seq);data(relay,host.socket,seq)}
 assert.equal(host.socket.received.length,9);assert.equal(app.socket.received.length,8);
 assert.equal(app.socket.closed,false);assert.equal(host.socket.closed,false);
 data(relay,app.socket,9);assert.equal(app.socket.closed,true);assert.equal(host.socket.closed,true);
 assert.equal(host.socket.received.length,9);
});
test('v2 acknowledgements slide the window strictly in order',()=>{
 const {a,h,relay}=setup(8);
 for(let seq=1;seq<=8;seq++)data(relay,a,seq);
 ack(relay,h,1);ack(relay,h,2);assert.equal(a.meta.acked,2);assert.equal(a.received.length,2);
 data(relay,a,9);data(relay,a,10);assert.equal(h.received.length,10);assert.equal(a.closed,false);
 data(relay,a,11);assert.equal(a.closed,true);assert.equal(h.closed,true);
 for(const invalid of [[2],[1,1],[1,3],[9]]){
  const {a,h,relay}=setup(8);for(let seq=1;seq<=8;seq++)data(relay,a,seq);
  for(const seq of invalid)ack(relay,h,seq);
  assert.equal(a.closed,true,String(invalid));assert.equal(h.closed,true,String(invalid));
 }
 const idle=setup(8);data(idle.relay,idle.a,1);ack(idle.relay,idle.h,1);ack(idle.relay,idle.h,2);
 assert.equal(idle.a.closed,true);assert.equal(idle.h.closed,true);
});
test('v2 keeps size, sequence, stream budget and missing-window checks',()=>{
 for(const invalid of [frame(0,2,[1]),frame(0,1),frame(2,1,[1]),new ArrayBuffer(65537)]){const {a,h,relay}=setup(8);relay.webSocketMessage(a,invalid);assert.equal(a.closed,true);assert.equal(h.closed,true);}
 const big=setup(8);big.a.meta.bytes=2*1024*1024*1024-5;big.relay.webSocketMessage(big.a,frame(0,1,[1]));assert.equal(big.a.closed,true);
 const legacy=setup(8);delete legacy.a.meta.window;delete legacy.a.meta.acked;data(legacy.relay,legacy.a,1);assert.equal(legacy.a.closed,true);assert.equal(legacy.h.closed,true);
});
test('v2 app with an old v1 host gets a v1 stream',async()=>{
 const {relay,host,app}=await pair(V1,BOTH);
 assert.equal(host.response.headers.get('Sec-WebSocket-Protocol'),V1);
 assert.equal(app.response.headers.get('Sec-WebSocket-Protocol'),V1);
 assert.deepEqual(host.socket.received,['paired']);
 assert.equal(app.socket.meta.window,1);assert.equal(host.socket.meta.window,1);
 data(relay,app.socket,1);data(relay,app.socket,2);assert.equal(app.socket.closed,true);assert.equal(host.socket.closed,true);
});
test('old v1 app with a v2 host gets a v1 stream and the plain paired greeting',async()=>{
 const {relay,host,app}=await pair(BOTH,V1);
 assert.equal(host.response.headers.get('Sec-WebSocket-Protocol'),V2);
 assert.equal(app.response.headers.get('Sec-WebSocket-Protocol'),V1);
 assert.deepEqual(host.socket.received,['paired']);
 assert.equal(app.socket.meta.window,1);assert.equal(host.socket.meta.window,1);
 data(relay,host.socket,1);data(relay,host.socket,2);assert.equal(host.socket.closed,true);assert.equal(app.socket.closed,true);
});
test('bad protocol header is refused with 403 before any socket is accepted',async()=>{
 await withWorkersGlobals(async()=>{
  const {sockets,relay}=runtime();
  for(const [role,header] of [['host','studio-stream-v3'],['app','studio-stream-v1, studio-stream-v9'],['app','studio-stream-v1,']]){
   const {response}=await open(relay,sockets,role,header);assert.equal(response.status,403);
  }
  assert.equal(sockets.length,0);
 });
});
test('an app is only paired with a compatible host and prefers a v2 host',()=>{
 const host=(id,offer,extra={})=>({...socket({id,role:'host',peer:null,offered:offer,deadline:Date.now()+1000,...extra}),readyState:WebSocket.OPEN});
 const relay=new StudioRelay({getWebSockets:()=>[]},env), now=Date.now();
 const old=host('old',{v1:true,v2:false}), modern=host('new',{v1:true,v2:true}), only2=host('only2',{v1:false,v2:true});
 assert.equal(relay.idleHost([old,modern],{v1:true,v2:true},now),modern);
 assert.equal(relay.idleHost([old,modern],{v1:true,v2:false},now),old);
 assert.equal(relay.idleHost([only2],{v1:true,v2:false},now),null);
 assert.equal(relay.idleHost([old],{v1:false,v2:true},now),null);
 assert.equal(relay.idleHost([old],{v1:true,v2:true},now),old);
 assert.equal(relay.idleHost([host('busy',{v1:true,v2:true},{peer:'x'}),host('expired',{v1:true,v2:true},{deadline:0})],{v1:true,v2:true},now),null);
 assert.equal(relay.idleHost([host('preupgrade',undefined)],{v1:true,v2:false},now),null);
});
test('sockets left by an older relay version are retired with 1012, never paired, and do not hold the host cap',async()=>{
 await withWorkersGlobals(async()=>{
  const {sockets,relay}=runtime();
  const live=(meta,state=WebSocket.OPEN)=>({...socket({peer:null,bytes:0,sequence:0,deadline:Date.now()+60000,...meta}),readyState:state});
  // A deferred code update keeps hibernated sockets: eight idle v1-code hosts
  // (the old attachment has no offer, window or acked) and one v1-code stream.
  const stale=[];
  for(let i=0;i<8;i++)stale.push(live({id:'old'+i,role:'host',pending:0}));
  stale.push(live({id:'oldapp',role:'app',peer:'oldhost',pending:0}),live({id:'oldhost',role:'host',peer:'oldapp',pending:0}));
  const expired=live({id:'expired',role:'host',offered:{v1:true,v2:true},window:1,acked:0,deadline:Date.now()-1});
  const closing=live({id:'closing',role:'host',pending:0},WebSocket.CLOSING);
  const current=live({id:'current',role:'app',peer:'elsewhere',offered:{v1:true,v2:true},window:8,acked:0});
  sockets.push(...stale,expired,closing,current);
  const host=await open(relay,sockets,'host',BOTH);
  assert.equal(host.response.status,101);
  for(const s of stale){assert.equal(s.closed,true,s.meta.id);assert.equal(s.closeCode,1012,s.meta.id);}
  assert.equal(expired.closeCode,1001);
  assert.equal(closing.closed,false);assert.equal(current.closed,false);
  const app=await open(relay,sockets,'app',BOTH);
  assert.equal(app.response.status,101);
  assert.equal(app.response.headers.get('Sec-WebSocket-Protocol'),V2);
  assert.equal(app.socket.meta.peer,host.socket.meta.id);assert.equal(host.socket.meta.peer,app.socket.meta.id);
  assert.deepEqual(host.socket.received,['paired-v2']);
  assert.equal(app.socket.meta.window,8);
  assert.ok(stale.every(s=>s.received.length===0));
 });
});
test('a stream left by the older relay fails closed on its next data or ACK',()=>{
 for(const kind of [0,1]){
  const old=(id,peer)=>socket({id,peer,role:id==='a'?'app':'host',bytes:0,sequence:1,pending:1,deadline:Date.now()+1000});
  const a=old('a','h'),h=old('h','a'),relay=new StudioRelay({getWebSockets:()=>[a,h]},env);
  relay.webSocketMessage(a,kind===0?frame(0,2,[1]):frame(1,1));
  assert.equal(a.closed,true);assert.equal(h.closed,true);assert.equal(h.received.length,0);
 }
});


// Identical BEFORE/AFTER tests: in-memory Worker runtime; fake wall clock only.
for (const version of [V1, BOTH]) {
 test(`REL002 active 31-minute stream survives with original ACK window: ${version}`,async()=>{
  const saved=Date.now;let now=1_700_000_000_000;Date.now=()=>now;
  try {
   const {relay,host,app}=await pair(version,version);
   for(let seq=1;seq<=62;seq++){
    now+=30_000;
    data(relay,app.socket,seq);ack(relay,host.socket,seq);
    data(relay,host.socket,seq);ack(relay,app.socket,seq);
    assert.equal(app.socket.closed,false,`active app retired at ${seq*30}s`);
    assert.equal(host.socket.closed,false,`active host retired at ${seq*30}s`);
   }
   assert.equal(app.socket.meta.sequence,62);assert.equal(host.socket.meta.sequence,62);
  }finally{Date.now=saved}
 });
 test(`REL002 idle stream rejects next traffic after existing 30-minute inactivity bound: ${version}`,async()=>{
  const saved=Date.now;let now=1_700_000_000_000;Date.now=()=>now;
  try{const {relay,host,app}=await pair(version,version);now+=31*60_000;data(relay,app.socket,1);
   assert.equal(app.socket.closed,true);assert.equal(host.socket.closed,true);assert.equal(host.socket.received.length,1);
  }finally{Date.now=saved}
 });
}
test('REL002 renewed lifetime never relaxes independent byte budgets, replay or forged ACK',async()=>{
 const saved=Date.now;let now=1_700_000_000_000;Date.now=()=>now;
 try{
  for(const version of [V1,BOTH])for(const direction of ['app','host']){
   const {relay,host,app}=await pair(version,version),from=direction==='app'?app.socket:host.socket,to=direction==='app'?host.socket:app.socket;
   from.meta.bytes=2*1024*1024*1024-5;data(relay,from,1);
   assert.equal(from.closed,true);assert.equal(to.closed,true);
  }
  for(const invalid of [frame(1,1),frame(0,0,[1]),'text',new ArrayBuffer(65537)]){
   const {relay,host,app}=await pair(BOTH,BOTH),deadline=app.socket.meta.deadline;
   now+=60_000;relay.webSocketMessage(app.socket,invalid);
   assert.equal(app.socket.closed,true);assert.equal(host.socket.closed,true);assert.equal(app.socket.meta.deadline,deadline);
  }
  const {relay,host,app}=await pair(BOTH,BOTH);data(relay,app.socket,1);ack(relay,host.socket,1);
  const deadline=app.socket.meta.deadline;now+=60_000;data(relay,app.socket,1);
  assert.equal(app.socket.closed,true);assert.equal(host.socket.closed,true);assert.equal(app.socket.meta.deadline,deadline);
 }finally{Date.now=saved}
});
