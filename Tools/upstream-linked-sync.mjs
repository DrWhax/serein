import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';

// Execute the pinned decision bodies. Storage, queueing, clock and remote
// delivery are controlled here. Codes 0/4 are copies of the original, 1/2
// are recipient updates, 3 a read, 5/6 competing edits and 7 a restart.
export async function compareLinkedSync({run,source,extract,states,tag,commit,root}) {
  const incoming=source('messages/handleDataMessage.preload.ts');
  const background=source('background.preload.ts');
  const edit=source('util/handleEditMessage.preload.ts');
  const waiting=source('messageModifiers/Edits.preload.ts');
  const code=[
    states,
    extract(source('messageModifiers/MessageReceipts.preload.ts'),'function getNewSendStateByConversationId(',
      'async function addToDeleteSentProtoBatcher('),
    'function initial(data) { const timestamp=data.timestamp;',
    extract(background,'    const ourId = window.ConversationController.getOurConversationIdOrThrow();\n\n    const { unidentifiedStatus', '    await pMap('),
    extract(background,'    let unidentifiedDeliveries: Array<string> = [];','    const partialMessage:'),
    'return {sendStateByConversationId,unidentifiedDeliveries,body:1,timestamp}; }',
    'async function sent(existingMessage,data) {',
    ' const type="outgoing",idLog="fixture",message={attributes:{}},confirm=()=>{};',
    ' const initialMessage={timestamp:data.timestamp};',
    extract(incoming,'    const isUpdate = Boolean(data && data.isRecipientUpdate);','    // GroupV2'),
    'return initial(data); }',
    'function pending(editValues) { const sentAt=100,messageAttributes={conversationId:"group"};',
    extract(waiting,'  const matchingEdits = editValues.filter','  if (matchingEdits.length'),
    'return matchingEdits; }',
    'function apply(mainMessage,body) { const idLog="edit",editAttributes={message:{timestamp:body+99}};',
    extract(edit,'  let editHistory: ReadonlyArray<EditHistoryType>', '  const upgradedEditedMessageData'),
    'const editedMessage={timestamp:body+99,body,sendStateByConversationId:initial({timestamp:body+99,unidentifiedStatus:[{destinationServiceId:"a"}]}).sendStateByConversationId};',
    extract(edit,'  editHistory = [editedMessage, ...editHistory];','  // Update all the editable attributes'),
    'mainMessage.editHistory=editHistory; mainMessage.body=editHistory[0].body; mainMessage.editMessageTimestamp=editedMessage.timestamp; }',
    '({sent,apply,pending,updateMessageSendStateWithReceipt})'
  ].join('\n');
  let known;
  const api=run(code,{
    messageReceiptTypeSchema:{enum:{Delivery:1,Read:2,View:3}},
    log:{warn(){},info(){}},getMessageIdForLogging:()=>'',getAuthorId:()=>'me',
    getOwn:(o,k)=>Object.hasOwn(o,k)?o[k]:undefined,isNotNil:x=>x!=null,
    window:{ConversationController:{getOurConversationIdOrThrow:()=>'self',
      get:id=>known.has(id)?{id}:null,lookupOrCreate:({serviceId:id})=>{known.add(id);return {id};}},
      MessageCache:{register:m=>m,saveMessage:async()=>{}}}
  });
  const linkedSync=[];
  for (let seed=0;seed<32;seed++) {
    const replicas=[];
    for (let device=0;device<3;device++) {
      const events=[0,1,2,3,4,5,6,1,3,5,6,7];
      let x=seed*3+device+1;
      for (let i=events.length-1;i>0;i--) {
        x=(1664525*x+1013904223)>>>0;
        const j=x%(i+1);
        [events[i],events[j]]=[events[j],events[i]];
      }
      // All replicas receive the final recipient sets, even if an earlier
      // update was delivered before the original.
      events.push(1,2,3);
      known=new Set(['self','a']);
      let row,queued=[];
      const trace=[];
      for (const event of events) {
        if ([0,1,2,4].includes(event)) {
          const update=event===1 || event===2;
          const existing=row && {attributes:row,get:k=>row[k],set:values=>Object.assign(row,values)};
          const fresh=await api.sent(existing,{timestamp:100,isRecipientUpdate:update,
            unidentifiedStatus:[{destinationServiceId:event===1?'b':'a',unidentified:update}]});
          if (fresh) {
            row=fresh;
            for (const item of api.pending(queued)) api.apply(row,item.body);
            queued=[];
          }
        } else if (event===3 && row) {
          Object.assign(row,api.updateMessageSendStateWithReceipt(row,{receiptSync:{
            messageSentAt:row.editMessageTimestamp ?? 100,sourceConversationId:'a',type:2,receiptTimestamp:105}}));
        } else if (event===5 || event===6) {
          if (row) api.apply(row,event-3);
          else queued.push({targetSentTimestamp:100,fromId:'me',conversationId:'group',body:event-3});
        } else if (event===7) {
          ({row,queued}=structuredClone({row,queued}));
        }
        const status=row?.sendStateByConversationId;
        const hidden=new Set(row?.unidentifiedDeliveries);
        trace.push([row?.body??0,status?.a?.status==='Read'?4:status?.a?2:0,status?.b?2:0,
          Number(hidden.has('a')),Number(hidden.has('b')),row?.editHistory?.length??0].join(''));
      }
      replicas.push({events,trace});
    }
    linkedSync.push(replicas);
  }
  const path=root+'Verification/System/desktop-linked-sync.json';
  const output=JSON.stringify({tag,commit,linkedSync})+'\n';
  if (process.argv[2]==='--candidate') writeFileSync(path,output,{flag:'wx'});
  else if (['--write','--write-linked-sync'].includes(process.argv[2])) writeFileSync(path,output);
  else assert.equal(readFileSync(path,'utf8')===output,true,'Review Desktop linked-device sync decisions');
  console.log('Desktop linked sync: 32 schedules, 3 replicas, 1440 transitions');
}
