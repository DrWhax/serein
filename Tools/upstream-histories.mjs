// Deterministic transport schedules. A separate contact isolates the identity
// projection from other fields carried by a storage-service contact record.
import { writeFileSync } from 'node:fs';
import assert from 'node:assert/strict';

export async function histories({api, env, receive, path}) {
  const all = [];
  const make = attrs => {
    const c = new api.Conversation(attrs);
    c.isGroupV1AndDisabled = () => false;
    return c;
  };
  for (let seed = 1; seed <= 2048; seed++) {
    let rng = seed;
    function pick(n) {
      rng ^= rng << 13; rng ^= rng >>> 17; rng ^= rng << 5;
      return (rng >>> 0) % n;
    }
    const peers = Array.from({length:3}, () => ({
      c: make({expireTimerVersion:1, blocked:false, profileSharing:false}), key:0, refresh:false, offline:false,
    }));
    const queue = [], steps = [];
    const observe = () => peers.flatMap(p => [p.c.get('expireTimerVersion'),p.c.get('expireTimer') || 0,
      Number(p.c.isBlocked()), Number(p.c.get('profileSharing')),p.key,Number(p.refresh),Number(p.offline)]);
    async function deliver([i,op,x=0,y=0]) {
      const p = peers[i], c = p.c;
      env.chat = c;
      assert(!p.offline || op === 'up');
      if (op === 'down') p.offline = true;
      if (op === 'up') {
        assert(p.offline);
        p.offline = false;
        p.c = make(JSON.parse(JSON.stringify(c.attributes)));
      }
      if (op === 'local') {
        await c.updateExpirationTimer(x || undefined,{reason:'test', receivedAt:1});
        for (let j=0;j<3;j++) if (j!==i) queue.push([j,'timer',x,c.get('expireTimerVersion')]);
      }
      if (op === 'timer') {
        const calls = [], update = c.updateExpirationTimer.bind(c);
        c.updateExpirationTimer = (...args) => calls.push(update(...args));
        const data = {expireTimer:x || undefined,expireTimerVersion:y,flags:2};
        receive(c,make({...data,received_at:1,received_at_ms:1,sent_at:1}),data);
        await Promise.all(calls);
        delete c.updateExpirationTimer;
      }
      if (op === 'request') await c.applyMessageRequestResponse(x,{source:'linked'},{shouldSave:false});
      if (op === 'identity') {
        env.chat = make({verified:0});
        env.itemStorage.get = () => !y;
        env.signalProtocolStore = {
          VerifiedStatus: {DEFAULT:0, VERIFIED:1, UNVERIFIED:2},
          getIdentityRecord: () => p.key ? {publicKey:[p.key]} : null,
          updateIdentityAfterSync: () => { p.key=x; return {shouldAddVerifiedChangedMessage:false}; },
        };
        const result = await api.mergeContactRecord('next',9,{aci:env.chat.getServiceId(),identityKey:[x],
          identityState:0, profileKey:[],mutedUntilTimestamp:0n});
        p.refresh = !!result.needsProfileFetch;
      }
      steps.push({i,op,x,y,state:observe()});
    }
    const a=pick(3), b=(a+1)%3, c=(b+1)%3;
    const duration=()=>[0,1,30,60,86400,604800][pick(6)];
    await deliver([c,'down']);
    await deliver([a,'local',duration()]);
    await deliver([b,'local',duration()]);
    await deliver([a,'request',3]);
    await deliver([b,'identity',1,1]);
    await deliver([b,'identity',2,0]);
    for (let j=0;j<12;j++) {
      const target=pick(3);
      queue.push(pick(2) ? [target,'request',[1,3,5,6][pick(4)]] : [target,'identity',1+pick(4),pick(2)]);
    }
    queue.push(queue[pick(queue.length)]);
    for (let k=0;k<4;k++) {
      const ready=queue.filter(x=>x[0]!==c);
      if (ready.length) await deliver(queue.splice(queue.indexOf(ready[pick(ready.length)]),1)[0]);
    }
    await deliver([c,'up']);
    while (queue.length) await deliver(queue.splice(pick(queue.length),1)[0]);
    all.push(steps);
  }
  assert(all.every(t=>t.length===24));
  writeFileSync(path, JSON.stringify(all)+'\n');
  console.log('Desktop histories 2048 schedules, 49152 events, 147456 replica comparisons');
}
