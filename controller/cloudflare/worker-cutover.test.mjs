import test from 'node:test';
import assert from 'node:assert/strict';
import {admission,StudioRelay} from './worker.mjs';
const APP_AUTH='Basic '+Buffer.from('synthetic-legacy-app:'+'a'.repeat(64)).toString('base64');
const HOST_AUTH='Basic '+Buffer.from('synthetic-legacy-host:'+'b'.repeat(64)).toString('base64');
test('reviewed legacy cutover rejects formerly valid legacy admission',()=>{
 const request=new Request('https://relay.example/studio/v1/stream',{headers:{Authorization:APP_AUTH,Upgrade:'websocket','Sec-WebSocket-Protocol':'studio-stream-v1'}});
 assert.equal(admission(request,{APP_AUTH,HOST_AUTH,LEGACY_DISABLED:'true'}).status,426);
 assert.equal(admission(request,{APP_AUTH,HOST_AUTH}).role,'app');
});
test('legacy established stream is retired on next traffic after cutover',()=>{
 globalThis.WebSocket={OPEN:1,CLOSING:2};
 const make=(id,peer)=>({meta:{id,peer,mode:'legacy'},closed:false,deserializeAttachment(){return this.meta},close(){this.closed=true}});
 const a=make('a','h'),h=make('h','a');const relay=new StudioRelay({getWebSockets:()=>[a,h]},{LEGACY_DISABLED:'true'});
 relay.webSocketMessage(a,new ArrayBuffer(6));assert.equal(a.closed,true);assert.equal(h.closed,true);
});
