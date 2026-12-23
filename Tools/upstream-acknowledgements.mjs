import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';

// Two recipients and two revisions. Run the pinned receipt target filter,
// receipt updater, send reducer and edit property helpers. The cache, clock
// and order of transport completions are supplied by this harness.
export function compareAcknowledgements({run,source,extract,states,tag,commit,root}) {
  const receipts = source('messageModifiers/MessageReceipts.preload.ts');
  const edits = source('util/editHelpers.std.ts');
  const code = states + extract(edits,'export function getPropForTimestamp','export function updateAttachment(')
    + extract(receipts,'function getTargetMessage(', 'const wasDeliveredWithSealedSender')
    + extract(receipts,'function getNewSendStateByConversationId(', 'async function addToDeleteSentProtoBatcher(');
  const log = {warn(){}};
  const syncCode = extract(source('messages/send.preload.ts'), '    const sendEntries = Object.entries(', '    return handleMessageSend(');
  const sync = [
    'function project(attributes,targetTimestamp,dataMessage) {',
    'const ourConversation={id:"self"}, message={attributes,get:k=>attributes[k]};',
    'const isSendingEdit=targetTimestamp!==attributes.timestamp;',
    syncCode,
    'return {peers:[...conversationIdsSentTo].sort().join(""),body:encodedContent.encodedEditMessage ?? encodedContent.encodedDataMessage};',
    '}'
  ].join('\n');
  const api = run(code + '\n'+sync+'\n;({project,getTargetMessage,getChangesForPropAtTimestamp,updateMessageSendStateWithReceipt,sendStateReducer,SendActionType})', {
    map:(xs,f)=>Array.from(xs,f),filter:(xs,f)=>Array.from(xs).filter(f),isNotNil:x=>x!=null,
    log, getMessageIdForLogging:()=>"fixture", isNumber: n=>typeof n === 'number', strictAssert:assert, isOutgoing:()=>true, isStory:()=>false,
    getOwn:(o,k)=>Object.hasOwn(o,k) ? o[k] : undefined, window:{MessageCache:{register:m=>m}},
    MessageModel:class { constructor(m) { this.attributes=m; } },
    messageReceiptTypeSchema:{enum:{Delivery:1,Read:2,View:3}}
  });
  const ranks = ['Failed','Pending','Sent','Delivered','Read','Viewed'];
  const receiptTargets = ranks.map(status => Boolean(api.getTargetMessage({
    sourceConversationId:'a', targetTimestamp:100,
    messagesMatchingTimestamp:[{timestamp:100,sendStateByConversationId:{a:{status}}}]
  })));
  const acknowledgements = [];
  for (let seed=0;seed<128;seed++) {
    const make = () => ({a:{status:'Pending'},b:{status:'Pending'}});
    const message = {timestamp:100,editMessageTimestamp:101,sendStateByConversationId:make(),
      editHistory:[{timestamp:101,sendStateByConversationId:make()},{timestamp:100,sendStateByConversationId:make()}]};
    const deferred = [[],[],[],[]];
    const events = Array.from({length:16},(_,i)=>i);
    let x=seed+7;
    for (let i=15;i>0;i--) {
      x=(1664525*x+1013904223)>>>0;
      const j=x%(i+1);
      [events[i],events[j]]=[events[j],events[i]];
    }
    events.push(events[0],events[3]);
    const trace=[],devices=[],transcripts=[];
    for (const [i,event] of events.entries()) {
      const slot=event>>2, action=event%4, peer=slot%2?'b':'a', rev=slot>>1, time=100+rev;
      const sourceDevice=1+((seed+i)%3);
      devices.push(sourceDevice);
      const apply = receipt => Object.assign(message,api.updateMessageSendStateWithReceipt(message,receipt));
      if (action===0) {
        const old=message.editHistory[1-rev].sendStateByConversationId;
        const state=api.sendStateReducer(old[peer],{type:api.SendActionType.Sent,updatedAt:i+1});
        Object.assign(message,api.getChangesForPropAtTimestamp({message,log,targetTimestamp:time,
          prop:'sendStateByConversationId', value:{...old,[peer]:state}}));
        deferred[slot].splice(0).forEach(apply);
      } else {
        const receipt={receiptSync:{sourceDevice,messageSentAt:time,sourceConversationId:peer,type:action,receiptTimestamp:i+1}};
        if (api.getTargetMessage({sourceConversationId:peer,messagesMatchingTimestamp:[message],targetTimestamp:time})) apply(receipt);
        else deferred[slot].push(receipt);
      }
      const pair = m => ['a','b'].map(id=>ranks.indexOf(m.sendStateByConversationId[id].status));
      if (action===0) {
        const projected = api.project(message,time,rev ? 'b':'a');
        transcripts.push(projected.peers + ':' + projected.body);
      }
      trace.push([...pair(message.editHistory[1]),...pair(message.editHistory[0]),...pair(message)].join(''));
    }
    acknowledgements.push({events,devices,trace,transcripts});
  }
  const path=root+'Verification/System/desktop-acknowledgements.json';
  const output=JSON.stringify({tag,commit,receiptTargets,acknowledgements})+'\n';
  if (process.argv[2]==='--candidate') writeFileSync(path,output,{flag:'wx'});
  else if (['--write','--write-acks'].includes(process.argv[2])) writeFileSync(path,output);
  else assert.equal(readFileSync(path,'utf8')===output,true,'Review the Desktop acknowledgement fixture');
  console.log('Desktop acknowledgements: 128 histories, 2304 transitions');
}
