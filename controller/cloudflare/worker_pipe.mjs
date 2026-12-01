// Test-only Workers API stand-ins, matching canonical worker.test.mjs pattern.
// Actual admission/fetch/frame logic is imported unchanged from private worker.
// Owner mode (init without "worker") drives one StudioRelay directly, as before.
// Worker mode (init with "worker": true) drives the default fetch handler with
// an in-memory Durable Object namespace (async storage, alarms, hibernation),
// so Swift/Python pipe tests can enroll a route and use it end to end.
import readline from 'node:readline';
import {webcrypto} from 'node:crypto';
import worker,{StudioRelay} from './worker.mjs';
import {Namespace} from './worker_testkit.mjs';
if(!globalThis.crypto)globalThis.crypto=webcrypto;
globalThis.WebSocket={OPEN:1,CLOSING:2};
globalThis.Response=class{constructor(body,init={}){Object.assign(this,init);this.body=body??null;this.headers=new Headers(init.headers)}async json(){return JSON.parse(this.body)}async text(){return this.body??''}};
let current=null;const sockets=[],byName=new Map();
function emit(x){process.stdout.write(JSON.stringify(x)+'\n')}
function socket(){return{meta:{},readyState:1,name:null,deserializeAttachment(){return structuredClone(this.meta)},serializeAttachment(x){this.meta=structuredClone(x)},send(x){if(!this.name)throw Error('unbound fixture endpoint');emit({event:'delivery',name:this.name,...(typeof x==='string'?{text:x}:{frame:Buffer.from(x).toString('base64')})})},close(code){this.readyState=2;emit({event:'closed',name:this.name,code})}}}
globalThis.WebSocketPair=class{constructor(){this[0]={};this[1]=socket()}};
let relay,env=null;const realNow=Date.now;
const handler=s=>env?s.object.instance():relay;
async function command(q){
 if(q.op==='init'){
  if(q.worker){env={...q.env};env.USAGE={points:[],writeDataPoint(p){this.points.push(p)}};env.RELAY=new Namespace(env);relay=null;return{ready:true,worker:true}}
  env=null;relay=new StudioRelay({getWebSockets:()=>sockets,acceptWebSocket:s=>sockets.push(s)},q.env);return{ready:true}
 }
 if(q.op==='open'){
  const req=new Request('https://relay.example'+q.path,{headers:{Authorization:q.authorization,Upgrade:'websocket','Sec-WebSocket-Protocol':q.protocol}});
  const response=env?await worker.fetch(req,env):await relay.fetch(req);if(response.status===101){const s=env?env.RELAY.accepted.at(-1):sockets.at(-1);s.name=q.name;byName.set(q.name,s)}return{status:response.status,protocol:response.headers.get('Sec-WebSocket-Protocol')};
 }
 if(q.op==='frame'){
  const from=byName.get(q.name);if(!from)throw Error('missing fixture endpoint');const b=Buffer.from(q.frame,'base64');const data=b.buffer.slice(b.byteOffset,b.byteOffset+b.byteLength);await handler(from).webSocketMessage(from,data);return{accepted:from.readyState===1};
 }
 if(q.op==='close'){const from=byName.get(q.name);if(from){await handler(from).webSocketClose(from);from.close(1000)}return{closed:true}}
 // Worker mode only below.
 if(!env)throw Error('unknown fixture command');
 if(q.op==='request'){
  // Any HTTP request through the default handler (enroll, route check, delete).
  const init={method:q.method??'GET',headers:q.headers??{}};if(q.body!==undefined)init.body=q.body;
  const response=await worker.fetch(new Request('https://relay.example'+q.path,init),env);
  const headers={};for(const k of ['cache-control','content-type','retry-after','allow'])if(response.headers.get(k)!==null)headers[k]=response.headers.get(k);
  return{status:response.status,headers,body:typeof response.body==='string'?response.body:null};
 }
 if(q.op==='hibernate'){env.RELAY.hibernate();return{hibernated:true}}
 if(q.op==='clock'){const offset=q.now_ms-realNow();Date.now=()=>realNow()+offset;return{now_ms:Date.now()}}
 if(q.op==='alarms'){await env.RELAY.runAlarms(Date.now());return{ran:true}}
 if(q.op==='points'){return{points:env.USAGE.points.map(p=>({event:p.blobs[0],route_hash:p.blobs[1],bytes:p.doubles[0],messages:p.doubles[1]}))}}
 throw Error('unknown fixture command');
}
for await(const line of readline.createInterface({input:process.stdin,crlfDelay:Infinity})){
 const q=JSON.parse(line);try{emit({id:q.id,result:await command(q)})}catch(e){emit({id:q.id,error:e.constructor.name})}
}
