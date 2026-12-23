// Exercise the pinned recipient selectors, including the real per-edit
// lookup and send-state ordering. Only the conversation store is simulated.
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import vm from 'node:vm';

export function compareDelivery({git, tag, commit, root, candidate}) {
  function part(file, start, end) {
    const src = git('show', commit + ':ts/' + file);
    const a = src.indexOf(start), b = src.indexOf(end, a + start.length);
    assert(a >= 0 && b > a, 'Review Desktop delivery extraction for ' + file);
    return src.slice(a,b).replaceAll('export ', '');
  }
  const status = 'messages/MessageSendState.std.ts';
  const entries = part(status, 'export enum SendStatus', 'export const UNDELIVERED');
  const SendStatus = Object.fromEntries(Array.from(entries.matchAll(/(\w+) = '(\w+)'/g), m=>[m[1],m[2]]));
  assert.equal(Object.keys(SendStatus).length,7);
  const common = part(status, 'const STATUS_NUMBERS', 'export const isFailed') +
    part('util/editHelpers.std.ts', 'export function getPropForTimestamp', 'export function getChangesForPropAtTimestamp');
  const delivery = [];
  for (const story of [false,true]) {
    const code = common + part(story ? 'jobs/helpers/sendStory.preload.ts' : 'jobs/helpers/sendNormalMessage.preload.ts',
      'function getMessageRecipients(', story ? 'async function markMessageFailed(' : 'async function getMessageSendData(');
    let flags;
    const peer = {attributes:{}, isBlocked:()=>!!(flags&4), isUnregistered:()=>!!(flags&8),
      isUntrusted:()=>!!(flags&16), getServiceId:()=> 'peer', getSendTarget:()=> 'peer'};
    const api = vm.runInNewContext(stripTypeScriptTypes(code) +
      '\n;({getMessageRecipients,SendStatus})', {SendStatus,isMe:()=>false,window:{ConversationController:{get:()=>peer}}});
    for (const status of Object.values(api.SendStatus)) {
      for (flags=0; flags<64; flags++) {
        const states = flags&1 ? {c:{status,isAlreadyIncludedInAnotherDistributionList:!!(flags&32)}} : {};
        const message = {get:()=>states,attributes:{sendStateByConversationId:{c:{status:'Pending'}},
          editHistory:[{timestamp:42,sendStateByConversationId:states}]}};
        const result = api.getMessageRecipients({log:console,message,targetTimestamp:42,
          conversation:{getMemberConversationIds:()=>new Set(flags&2 ? ['c']:[])}});
        const selected = story ? result.pendingSendRecipientServiceIds : result.recipientServiceIdsWithoutMe;
        delivery.push([Number(story),flags,api.SendStatus[status],selected.length]);
      }
    }
  }
  const path = root+'Verification/System/desktop-delivery.json';
  const result = JSON.stringify({tag,commit,delivery})+'\n';
  if (candidate || ['--write','--write-delivery'].includes(process.argv[2])) {
    writeFileSync(path,result,{flag:candidate?'wx':'w'});
  } else assert.equal(readFileSync(path,'utf8'),result,'Desktop delivery fixture changed');
  console.log('Desktop delivery: '+delivery.length+' recipient decisions');
}
