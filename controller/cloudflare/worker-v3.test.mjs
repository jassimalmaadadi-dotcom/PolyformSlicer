import test from 'node:test';
import assert from 'node:assert/strict';
import worker,{admission,StudioRelay,streamProtocol} from './worker.mjs';
const basic=(u,c)=>'Basic '+Buffer.from(u+':'+c.repeat(64)).toString('base64');
const env={APP_AUTH:basic('legacy-client-0001','c'),HOST_AUTH:basic('legacy-host-0001','e'),APP_AUTH_V3:basic('relay-client-0001','a'),HOST_AUTH_V3:basic('relay-host-v3-0001','d')};
const V3='studio-stream-auth-v3';
function request(role='app',mode='v3',auth=null,header=null){return new Request('https://relay.example/studio/'+(mode==='v3'?'v3':'v1')+'/'+(role==='app'?'stream':'host'),{headers:{Authorization:auth??env[mode==='v3'?(role==='app'?'APP_AUTH_V3':'HOST_AUTH_V3'):(role==='app'?'APP_AUTH':'HOST_AUTH')],Upgrade:'websocket','Sec-WebSocket-Protocol':header??(mode==='v3'?V3:'studio-stream-v2, studio-stream-v1')}})}
function socket(meta={}){return {meta,received:[],readyState:1,closed:false,deserializeAttachment(){return structuredClone(this.meta)},serializeAttachment(x){this.meta=structuredClone(x)},send(x){this.received.push(x)},close(code){this.readyState=2;this.closed=true;this.code=code}}}
async function runtime(fn){const saved={Response:globalThis.Response,WebSocketPair:globalThis.WebSocketPair,WebSocket:globalThis.WebSocket,setTimeout:globalThis.setTimeout};globalThis.WebSocket={OPEN:1,CLOSING:2};globalThis.Response=class{constructor(body,init={}){Object.assign(this,init);this.headers=new Headers(init.headers)}};globalThis.WebSocketPair=class{constructor(){this[0]={};this[1]=socket()}};globalThis.setTimeout=(f)=>saved.setTimeout(f,0);const sockets=[];const relay=new StudioRelay({getWebSockets:()=>sockets,acceptWebSocket:s=>sockets.push(s)},env);try{return await fn({relay,sockets})}finally{Object.assign(globalThis,saved)}}
async function open(r,role,mode){const response=await r.relay.fetch(request(role,mode));return{response,socket:response.status===101?r.sockets.at(-1):null}}
function frame(kind,seq,payload=[]){const a=new Uint8Array(5+payload.length);a[0]=kind;new DataView(a.buffer).setUint32(1,seq);a.set(payload,5);return a.buffer}
test('v3 admission uses independent role tokens, exact path/version and no legacy fallback',()=>{
 assert.deepEqual(admission(request(),env),{role:'app',mode:'v3'});assert.deepEqual(admission(request('host'),env),{role:'host',mode:'v3'});
 for(const token of [env.APP_AUTH,env.HOST_AUTH,env.HOST_AUTH_V3,basic('mac-gateway-0001','b')])assert.equal(admission(request('app','v3',token),env).status,401);
 assert.equal(admission(request('host','v3',env.APP_AUTH_V3),env).status,401);
 for(const header of ['studio-stream-v1','studio-stream-v2',V3+', studio-stream-v2',''])assert.equal(admission(request('app','v3',null,header),env).status,403);
 assert.equal(admission(request('app','legacy',null,V3),env).status,403);
 for(const patch of [{APP_AUTH_V3:undefined},{HOST_AUTH_V3:env.APP_AUTH_V3},{APP_AUTH_V3:env.APP_AUTH}])assert.equal(admission(request(),{...env,...patch}).status,503);
 assert.deepEqual(admission(request('app','legacy'),env),{role:'app'});assert.deepEqual(admission(request('host','legacy'),env),{role:'host'});
 assert.equal(streamProtocol({v3:true},{v1:true,v2:true}),null);
});
test('default handler selects separate durable-object pools for legacy and v3',async()=>{
 const names=[];const e={...env,RELAY:{idFromName(n){names.push(n);return n},get(){return{fetch:async()=>({status:101})}}}};
 await worker.fetch(request('host','legacy'),e);await worker.fetch(request('host','v3'),e);
 assert.deepEqual(names,['studio-owner-prototype-v1','studio-owner-prototype-v3']);
});
test('actual fetch isolates legacy/v3 idle hosts and retains separate eight-host caps',async()=>runtime(async r=>{
 const legacy=[];for(let i=0;i<8;i++)legacy.push(await open(r,'host','legacy'));
 assert.equal((await open(r,'host','legacy')).response.status,503);
 const modern=await open(r,'host','v3');assert.equal(modern.response.status,101);
 const app=await open(r,'app','v3');assert.equal(app.response.status,101);assert.equal(app.socket.meta.peer,modern.socket.meta.id);
 assert.deepEqual(modern.socket.received,['paired-auth-v3']);assert.equal(app.socket.meta.window,8);
 for(const x of legacy)assert.equal(x.socket.meta.peer,null);
}));
test('v3 app with only legacy host never pairs or downgrades',async()=>runtime(async r=>{
 const legacy=await open(r,'host','legacy');const app=await open(r,'app','v3');assert.equal(app.response.status,503);assert.equal(legacy.socket.meta.peer,null);assert.deepEqual(legacy.socket.received,[]);
}));
test('legacy app with only v3 host never consumes new authenticated pool',async()=>runtime(async r=>{
 const modern=await open(r,'host','v3');const app=await open(r,'app','legacy');assert.equal(app.response.status,503);assert.equal(modern.socket.meta.peer,null);
}));
test('v3 actual frame handler preserves strict eight-window and ACK semantics',async()=>runtime(async r=>{
 const host=await open(r,'host','v3'),app=await open(r,'app','v3');for(let i=1;i<=8;i++)r.relay.webSocketMessage(app.socket,frame(0,i,[i]));assert.equal(host.socket.received.length,9);
 r.relay.webSocketMessage(host.socket,frame(1,1));r.relay.webSocketMessage(app.socket,frame(0,9,[9]));assert.equal(app.socket.closed,false);
 r.relay.webSocketMessage(app.socket,frame(0,10,[10]));assert.equal(app.socket.closed,true);assert.equal(host.socket.closed,true);
}));
