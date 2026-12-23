// Isolated decision projections from the same pinned Desktop checkout as
// upstream-storage-merge. The simulated transport never contacts Signal.
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import vm from 'node:vm';
import { compareLinkedSync } from './upstream-linked-sync.mjs';
import { compareAcknowledgements } from './upstream-acknowledgements.mjs';

export async function scenarios({ source, extract, api, env, receive, tag, commit, root }) {
  const rows = { groups: [], reactions: [], receipts: [], attachments: [], stories: [], sync: [], schedules: [] };
  // Node's native stripper accepts type-only syntax. Supply the two enum
  // objects from the pinned member names and values before stripping.
  const run = (ts, globals = {}) => vm.runInNewContext(stripTypeScriptTypes(
    ts.replaceAll('export ', '').replace(/enum (SendStatus|SendActionType) \{([^}]+)\}/g, (_, name, body) => {
      const entries = body.split(',').map(s => s.trim()).filter(Boolean).map((s, i) => {
        const [key,value] = s.split(' = ');
        assert.match(key, /^\w+$/);
        return [key, value == null ? i : value.replaceAll("'", '')];
      });
      return 'const ' + name + ' = ' + JSON.stringify(Object.fromEntries(entries)) + ';';
    })), globals);
  const fn = (text, begin) => extract(text, begin, '\n}\n') + '\n}';
  const inbound = source('messages/handleDataMessage.preload.ts');
  const gates = [
    extract(inbound, '    const areWeMember =', '    // We drop incoming messages for v1 groups'),
    extract(inbound, "    if (conversation.get('announcementsOnly'))", '    const messageId ='),
    extract(inbound, '    // Drop incoming messages to terminated groups', '    const { storyContext }'),
  ];
  const mayPost = run(`(function (conversation) {
    const type = 'incoming', sourceServiceId = 'sender', hasGroupV2Prop = true;
    const sender = {getServiceId: () => sourceServiceId}, log = {warn(){},info(){}}, idLog = 'group';
    function confirm() {}
    function isDirectConversation() { return false; }
    ${gates.join('\n')}
    return true;
  })`);
  for (let mask = 0; mask < 32; mask++) {
    const ok = mayPost({areWeAGroupMember: () => !!(mask & 1), hasMember: () => !!(mask & 2),
      isAdmin: () => !!(mask & 16), attributes: {}, idForLogging: () => 'group',
      get: k => !!(mask & (k === 'terminated' ? 4 : 8))});
    rows.groups.push([mask, Number(!!ok)]);
  }

  const states = extract(source('messages/MessageSendState.std.ts'), 'export enum SendStatus', 'export type SendStateByConversationId');
  const { sendStateReducer, SendActionType, isSent } = run(states + '\n({sendStateReducer, SendActionType, isSent})');
  compareAcknowledgements({run,source,extract,states,tag,commit,root});
  await compareLinkedSync({run,source,extract,states,tag,commit,root});
  const statuses = ['Failed', 'Pending', 'Sent', 'Delivered', 'Read', 'Viewed', 'Skipped'];
  const events = ['GotDeliveryReceipt', 'GotReadReceipt', 'GotViewedReceipt'];
  for (const status of statuses) for (const [i, event] of events.entries()) {
    const next = sendStateReducer({status, updatedAt: 1}, {type: SendActionType[event], updatedAt: 2});
    rows.receipts.push([statuses.indexOf(status), i, statuses.indexOf(next.status), next.updatedAt - 1]);
  }
  const conversations = {};
  const match = run([
    fn(source('messageModifiers/helpers/isValidSenderAciForConversation.dom.ts'), 'export function isValidSenderAciForConversation('),
    fn(source('messageModifiers/Reactions.preload.ts'), 'export function isMessageAMatchForReaction('),
    'isMessageAMatchForReaction',
  ].join('\n'), {
    itemStorage: {user:{getCheckedAci: () => 'me'}},
    window: {ConversationController:{get: id => conversations[id]}},
    getAuthor: m => conversations[m.author], getMessageSentTimestampSet: m => new Set([m.sent_at]),
    isMe: () => false, isStory: () => false, isOutgoingStory: () => false, isIncomingStory: () => false,
    isOutgoing: m => m.type === 'outgoing', isIncoming: m => m.type === 'incoming',
    isSent, getPropForTimestamp: ({message, prop}) => message[prop], log: {},
  });
  for (let mask = 0; mask < 16; mask++) for (const [index, status] of statuses.entries()) {
    conversations.sender = { id:'sender', getAci: () => 'sender', isBlocked: () => !!(mask & 4) };
    conversations.me = {id:'me'};
    conversations.group = { hasMember: () => !!(mask & 2), isBlocked: () => !!(mask & 8) };
    const author = mask & 1 ? 'me' : 'sender';
    const message = { type: mask & 1 ? 'outgoing' : 'incoming', sent_at: 1, author,
      conversationId: 'group', sendStateByConversationId:{sender:{status}} };
    rows.reactions.push([mask, index, Number(match({message, targetTimestamp: 1, targetAuthorAci: author,
      reactionSenderConversationId: 'sender', ourAci: 'me'}))]);
  }

  const queue = source('util/queueAttachmentDownloads.preload.ts');
  const size = source('util/AttachmentCrypto.std.ts');
  const auto = run([
    fn(source('util/logPadSize.std.ts'), 'export function logPadSize('),
    size.slice(size.indexOf('function getCiphertextSize(')),
    fn(source('types/AttachmentSize.std.ts'), 'export function isAttachmentTooLarge('),
    fn(queue, 'function isAutoDownloadEnabled('),
    '((attachment, settings, limit, sticker) => {',
    'options.settings = settings; options.limit = limit;',
    "if (sticker) return isAutoDownloadEnabled(attachment, 'photos', MAX_STICKER_AUTO_DOWNLOAD_SIZE);",
    'const isManualDownload = false;',
    extract(queue, '      const { contentType } = attachment;\n      if (!isManualDownload)', '      count += 1;'),
    'return true; })',
  ].join('\n'), (() => {
    const options = {};
    return { options, DEFAULT_AUTO_DOWNLOAD_ATTACHMENT: {}, itemStorage: { get: () => options.settings },
      getMaximumAutoDownloadSize: () => options.limit, RemoteConfig: {}, MediaTier: { STANDARD: 0 },
      IV_LENGTH: 16, ATTACHMENT_MAC_LENGTH: 32, MAX_VOICE_MESSAGE_AUTO_DOWNLOAD_SIZE: 102400,
      MAX_STICKER_AUTO_DOWNLOAD_SIZE: 102400, isVoiceMessage: a => a.voice, isVideo: t => t.startsWith('video/'),
      isImage: t => t.startsWith('image/'), isAudio: t => t.startsWith('audio/') };
  })());
  const types = ['image/png','video/mp4','audio/aac','application/pdf','audio/aac','image/webp'];
  for (const [kind, contentType] of types.entries()) for (const size of [1,541,542,1000,98000,102399,102400,210000]) {
    for (const limit of [591,592,102400,200000]) for (const enabled of [false,true]) {
      const ok = auto({size, contentType, voice: kind === 4}, {photos:enabled, videos:enabled, audio:enabled, documents:enabled}, limit, kind === 5);
      rows.attachments.push([kind,size,limit,Number(enabled),Number(ok === true)]);
    }
  }
  const members = run(`(function(distributionList, connected) {
    const MY_STORY_ID = 'mine', getSignalConnections = () => connected;
    ${extract(source('util/sendStoryMessage.preload.ts'), '      let distributionListMembers:', '      distributionListMembers.forEach(')}
    return distributionListMembers;
  })`);
  for (let mask = 0; mask < 16; mask++) {
    const actual = members({id: mask & 1 ? 'mine' : 'custom', isBlockList: !!(mask & 2),
      members: mask & 4 ? ['peer'] : []}, mask & 8 ? [{getServiceId: () => 'peer', isEverUnregistered: () => false}] : []);
    rows.stories.push([mask, Number(actual.includes('peer'))]);
  }
  const guard = run(`(function(envelope) {
    const ourAci='me', ourDeviceId=1;
    ${extract(source('textsecure/MessageReceiver.preload.ts'), '    if (envelope.sourceServiceId !== ourAci)', '    if (syncMessage.content?.sent)')
      .replace('const ourDeviceId = this.#storage.user.getDeviceId();', '')}
    return true;
  })`);
  for (const same of [0,1]) for (const device of [1,2,3]) {
    let allowed = false;
    try { allowed = guard({sourceServiceId: same ? 'me' : 'other', sourceDevice: device}); }
    catch (error) { assert.match(error.message, /^Received sync message from/); }
    rows.sync.push([same,device,Number(allowed)]);
  }
  await simulate(rows.schedules, api, env, receive, sendStateReducer, SendActionType);
  const path = root + 'Verification/System/desktop-scenarios.json';
  const output = JSON.stringify({tag, commit, ...rows}) + '\n';
  if (process.argv[2] === '--candidate') writeFileSync(path, output, {flag:'wx'});
  else if (process.argv[2] === '--write') writeFileSync(path, output);
  else assert.equal(readFileSync(path,'utf8') === output,true,'Review the Desktop scenario fixture');
  console.log('Desktop scenarios', Object.entries(rows).map(([k,v]) => k+'='+v.length).join(' '));
}

async function simulate(traces, api, env, receive, reduce, event) {
  const newChat = attrs => {
    const c = new api.Conversation(attrs);
    c.isGroupV1AndDisabled = () => false;
    return c;
  };
  // Independent replicas start at version one. Two offline edits race, and a
  // later explicit change reaches all three devices after both queues drain.
  for (let seed = 0; seed < 12; seed++) {
    const devices = Array.from({length:3}, () => newChat({expireTimerVersion:1, blocked:false, profileSharing:false}));
    const delivery = devices.map(() => ({status:'Sent'}));
    const pending = [], offline = new Set(), steps = [];
    async function step(index, op, x=0, y=0) {
      let c = devices[index];
      if (op === 'down') offline.add(index);
      if (op === 'up') {
        offline.delete(index);
        c = devices[index] = newChat(JSON.parse(JSON.stringify(c.attributes)));
      }
      if (op === 'local') {
        await c.updateExpirationTimer(x || undefined, {reason:'test',receivedAt:1});
        for (let to=0; to<3; ++to) if (to !== index) pending.push([to,'timer',x,c.get('expireTimerVersion')]);
      }
      if (op === 'timer') {
        assert(!offline.has(index));
        const promises = [], update = c.updateExpirationTimer.bind(c);
        c.updateExpirationTimer = (...args) => promises.push(update(...args));
        const input = {expireTimer:x || undefined, expireTimerVersion:y, flags:2};
        receive(c, newChat({...input,received_at:1,received_at_ms:1,sent_at:1}), input);
        await Promise.all(promises);
        delete c.updateExpirationTimer;
      }
      if (op === 'request') await c.applyMessageRequestResponse(x,{source:'linked'},{shouldSave:false});
      if (op === 'receipt') delivery[index] = reduce(delivery[index],{type:event[x ? 'GotReadReceipt' : 'GotDeliveryReceipt'],updatedAt:1});
      const states = devices.map((d,i) => [d.get('expireTimerVersion'),d.get('expireTimer')||0,
        Number(d.isBlocked()), Number(d.get('profileSharing')), ['Sent','Delivered','Read'].indexOf(delivery[i].status)]);
      steps.push({index,op,x,y,states});
    }
    const a = seed%3, b = (a+1)%3, c = (a+2)%3;
    await step(c,'down'); await step(a,'local',60); await step(b,'local',90);
    await step(a,'receipt',1); await step(a,'receipt',0); await step(b,'request',3);
    await step(c,'up'); await step(b,'down'); await step(b,'up');
    if (seed & 1) pending.reverse();
    const duplicate = pending[seed%pending.length];
    pending.push(duplicate);
    for (const item of pending.splice(0)) await step(...item);
    for (const i of [c,a,b]) await step(i,'request',1);
    await step(c,'local',300);
    for (const item of pending.splice(0)) await step(...item);
    assert.equal(new Set(devices.map(d => d.get('expireTimer'))).size,1);
    traces.push(steps);
  }
}
