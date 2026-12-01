// Offline acceptance check for 100 independent pairings. All times, customers and payloads are synthetic.
import assert from 'node:assert/strict';
import { installGlobals, makeEnv, enroll, connect, deliver, frame, withClock, hangUp } from './worker_testkit.mjs';
installGlobals();
await withClock(Date.UTC(2026, 10, 1), async clock => {
  const env = makeEnv(), clients = [];
  for (let i=0;i<100;i++) {
    const {body,s,response}=await enroll(env,{ip:'192.0.2.'+(i+1)});
    assert.equal(response.status,201);
    const h=await connect(env,'host',body.route,s.host); assert.equal(h.response.status,101);
    clients.push({s,route:body.route,host:h.socket});
  }
  env.RELAY.hibernate(); clock.advance(10*60*1000);
  let delivered=0, reconnected=0;
  for (const [i,c] of clients.entries()) {
    const app=await connect(env,'app',c.route,c.s.app); assert.equal(app.response.status,101);
    await deliver(app.socket,frame(0,1,[i]));
    assert.deepEqual([...new Uint8Array(c.host.received.at(-1))].slice(5),[i]);
    await deliver(c.host,frame(1,1));
    await deliver(c.host,frame(0,1,[255-i]));
    assert.deepEqual([...new Uint8Array(app.socket.received.at(-1))].slice(5),[255-i]);
    await deliver(app.socket,frame(1,1)); delivered+=2;
    await hangUp(app.socket);
    const again=await connect(env,'host',c.route,c.s.host);assert.equal(again.response.status,101);
    const client=await connect(env,'app',c.route,c.s.app);assert.equal(client.response.status,101);
    reconnected++;
  }
  console.log(JSON.stringify({environment:'in-memory worker, simulated time',independentRoutes:clients.length,idleMinutesBeforeWake:10,deliveredDataFrames:delivered,reconnectedPairs:reconnected}));
});
