import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import vm from 'node:vm';

export async function compareDecisions({ api, context: env, git, extract, tag, commit, root }) {
  const source = name => git('show', commit + ':ts/' + name);
  const noop = () => {};
  const DAY = 86400000, now = 1900000000000;
  const cases = { timer: [], request: [], edit: [], deletion: [], identity: [], revision: [] };
  const bits = row => row.map(Number);
  const chat = initial => (env.chat = new api.Conversation(initial));
  const max = 0xffffffff;
  const status = { DEFAULT: 0, VERIFIED: 1, UNVERIFIED: 2 };
  Object.assign(env, {
    Date: { now: () => now }, DAY, MAX_EXPIRE_TIMER_VERSION: max, INITIAL_EXPIRE_TIMER_VERSION: 1,
    isReservedConversation: c => !!c.reserved, isMe: c => !!c.me, isGroupV2: c => !!c.group,
    isStory: () => false, isGroupUpdate: () => false, isEndSession: () => false,
    isDirectConversation: c => !c.group, isMessageNoteToSelf: m => m.me,
    getSourceServiceId: m => m.sourceServiceId,
    getNormalDeleteMaxAgeMs: () => DAY, getAdminDeleteMaxAgeMs: () => DAY,
    log: { info: noop, warn: noop, error: noop }, Errors: { toLogFormat: String }, DataWriter: { updateConversation: noop },
    ReadStatus: {}, SeenStatus: {}, generateMessageId: () => ({}),
    MessageModel: class { constructor(a) { this.attributes = a; } get(k) { return this.attributes[k]; } },
    conversationQueueJobEnum: { enum: { DirectExpirationTimerUpdate: 1 } }, conversationJobQueue: { add: noop },
    constantTimeEqual: (a,b) => a.every((x,i) => x === b[i]),
  });
  Object.assign(env.Proto, {
    ContactRecord: { IdentityState: status }, DataMessage: { Flags: { EXPIRATION_TIMER_UPDATE: 2 } },
    Member: { Role: { ADMINISTRATOR: 2 } },
  });
  env.MessageRequestResponseSource.MRR_SYNC = 'linked';
  Object.assign(env.window.ConversationController, { getOurConversationOrThrow: () => ({ id: 'me' }), get: noop });
  let notices;
  env.window.MessageCache = { saveMessage: () => { notices++; }, register: noop };
  // Explicit updates install a duration in handleDataMessage before the
  // conversation method checks its version. Exercise both stages.
  const flag = extract(source('state/selectors/message.preload.ts'), 'export function isExpirationTimerUpdate(', '\n}') + '\n}';
  const handle = extract(source('messages/handleDataMessage.preload.ts'),
    '        if (!hasGroupV2Prop && !isStory(message.attributes)) {', '        if (initialMessage.profileKey &&');
  const receive = vm.runInNewContext(stripTypeScriptTypes(`
    ${flag.replace('export ', '')}
    (function (conversation, message, dataMessage) {
      const initialMessage = dataMessage, hasGroupV2Prop = false, sourceServiceId = 'peer', source = 'peer', idLog = 'fixture';
      ${handle}
    })`), env);
  for (const version of [1,2,7,max]) for (const next of [-1,0,1,2,6,7,8,max]) {
    for (const seconds of [0,60,90]) for (const explicit of next < 0 ? [0] : [0,1]) {
      const c = chat({ expireTimerVersion: version, expireTimer: 60 });
      c.isGroupV1AndDisabled = () => false;
      notices = 0;
      if (next < 0) {
        await c.updateExpirationTimer(seconds || undefined, { reason: 'fixture', receivedAt: 1 });
      } else {
        const pending = [];
        const update = c.updateExpirationTimer.bind(c);
        c.updateExpirationTimer = (...args) => pending.push(update(...args));
        const input = { expireTimer: seconds || undefined, expireTimerVersion: next, flags: explicit ? 2 : 0 };
        const message = chat({ ...input, received_at: 1, received_at_ms: now, sent_at: now });
        receive(c, message, input);
        await Promise.all(pending);
        if (message.get('expirationTimerUpdate')) notices++;
      }
      cases.timer.push(bits([version,next,seconds,explicit,c.get('expireTimerVersion'),c.get('expireTimer') || 0,notices]));
    }
  }
  for (let mask = 0; mask < 4; mask++) for (let response = 1; response <= 6; response++) {
    const c = chat({ blocked: !!(mask & 1), profileSharing: !!(mask & 2) });
    await c.applyMessageRequestResponse(response, { source: 'linked', blockedAt: now }, { shouldSave: false });
    cases.request.push(bits([mask,response,c.isBlocked(),c.get('profileSharing'),!!c.get('destroyed'),
                             !!c.get('isReported'),c.get('messageRequestResponseType')]));
  }
  const { authority } = await import('./upstream-authority.mjs');
  await authority({ source, extract, chat, env, tag, commit, root, now });
  const { scenarios } = await import('./upstream-scenarios.mjs');
  await scenarios({ source, extract, api, env, receive, tag, commit, root });
  if (process.env.SEREIN_DESKTOP_HISTORIES) {
    const { histories } = await import('./upstream-histories.mjs');
    await histories({api, env, receive, path:process.env.SEREIN_DESKTOP_HISTORIES});
  }
  const helpers = source('messages/helpers.std.ts');
  // Stop after the actual history update, before attachment download and
  // storage side effects. Track the displayed body as well as acceptance.
  const arrival = extract(source('util/handleEditMessage.preload.ts'),
    'const RECURSION_LIMIT =', '  const conversation = window.ConversationController.get(');
  Object.assign(env, {
    MessageModel: class { constructor(a) { this.attributes = a; } set(o) { Object.assign(this.attributes, o); } },
    getMessageIdForLogging: () => 'fixture', upgradeMessageSchema: x => x,
    getValidLinkPreviews: () => [], isVoiceMessage: () => false,
  });
  env.window.MessageCache.register = x => x;
  const edits = source('util/canEditMessage.dom.ts');
  const deletes = source('util/canDeleteForEveryone.dom.ts');
  const functions = [
    extract(helpers, 'export function isOutgoing(', '\n}') + '\n}',
    extract(helpers, 'export function isPoll(', '\n}') + '\n}',
    extract(source('util/timestamp.std.ts'), 'export function isMoreRecentThan(', '\n}') + '\n}',
    extract(source('util/isTooOldToEditMessage.std.ts'), 'export function isTooOldToEditMessage(', '\n}') + '\n}',
    arrival + '\n}',
    edits.slice(edits.indexOf('export const MESSAGE_MAX_EDIT_COUNT')),
    extract(source('util/getMessageAge.std.ts'), 'export function getMessageAge(', '\n}') + '\n}',
    deletes.slice(deletes.indexOf('export type DeleteForEveryoneMessage')),
  ].join('\n').replaceAll('export ', '');
  const decisions = vm.runInNewContext(stripTypeScriptTypes(functions +
    '\n({canEditMessage, isWithinMaxEdits, canReceiveDeleteForEveryone, handleEditMessage})'), env);
  const original = { type: 'incoming', conversationId: 'c', sourceServiceId: 'peer', body: '100', timestamp: 100, sent_at: 100 };
  for (const ts of [130, 120, 130, 90, 100, 120, 150, 150]) {
    const before = original.editHistory?.length ?? 0;
    await decisions.handleEditMessage(original, { conversationId: 'c', message: { timestamp: ts, body: String(ts) } });
    cases.revision.push(bits([ts, original.editHistory.length > before, original.body, original.editHistory.length]));
  }
  for (let mask = 0; mask < 64; mask++) for (const age of [DAY-1,DAY,DAY+1]) for (const count of [10,11]) {
    const message = {
      type: mask & 1 ? 'outgoing' : 'incoming', deletedForEveryone: !!(mask & 2),
      sms: !!(mask & 4), poll: mask & 8 ? {} : undefined, body: mask & 16 ? 'text' : '',
      me: !!(mask & 32), sent_at: now - age, editHistory: Array(count),
    };
    cases.edit.push(bits([mask,age,count,decisions.canEditMessage(message),decisions.isWithinMaxEdits(message)]));
  }
  for (let mask = 0; mask < 512; mask++) for (const age of [2*DAY,2*DAY+1]) {
    // A direct chat cannot be terminated. Group, reserved and self are disjoint.
    if ((mask & 4) && !(mask & 2)) continue;
    if ((mask & 3) === 3 || ((mask & 256) && (mask & 3))) continue;
    const result = decisions.canReceiveDeleteForEveryone({
      targetConversation: { me: !!(mask & 1), group: !!(mask & 2), terminated: !!(mask & 4), reserved: !!(mask & 256),
        membersV2: [{ aci: 'peer', role: mask & 8 ? 2 : 1 }] },
      targetMessage: { type: 'incoming', sourceServiceId: mask & 16 ? 'peer' : 'other', sent_at: now-age,
        deletedForEveryone: !!(mask & 32), sms: !!(mask & 64) },
      deleteServerTimestamp: now, deleteSentByAci: 'peer', isAdminDelete: !!(mask & 128),
    });
    cases.deletion.push(bits([mask,age,result.ok]));
  }
  for (let mask = 0; mask < 16; mask++) for (let local = 0; local < 3; local++) for (let remote = 0; remote < 3; remote++) {
    const c = chat({ verified: local, needsStorageServiceSync: true });
    const first = !!(mask & 1), known = !!(mask & 2), supplied = !!(mask & 4), match = !!(mask & 8);
    let applied = false, verified = known ? local : 0;
    env.itemStorage.get = () => !first;
    env.signalProtocolStore = {
      VerifiedStatus: status, getIdentityRecord: () => known ? { publicKey: [1] } : null,
      updateIdentityAfterSync: (_, value) => { applied = true; verified = value; return { shouldAddVerifiedChangedMessage: false }; },
    };
    const result = await api.mergeContactRecord('next', 9, {
      aci: c.getServiceId(), identityKey: supplied ? [match ? 1 : 2] : [],
      identityState: remote, profileKey: [], mutedUntilTimestamp: 0n,
    });
    cases.identity.push(bits([mask,local,remote,applied,verified,result.needsProfileFetch,c.get('needsStorageServiceSync')]));
  }
  const path = root + 'Verification/System/desktop-decisions.json';
  const output = JSON.stringify({ tag, commit, ...cases }) + '\n';
  if (process.argv[2] === '--candidate') writeFileSync(path, output, {flag:'wx'});
  else if (process.argv[2] === '--write') writeFileSync(path, output);
  else assert.equal(readFileSync(path, 'utf8') === output, true, 'Review the Desktop decision fixture');
  console.log('Desktop decisions', Object.entries(cases).map(([k,v]) => k + '=' + v.length).join(' '));
}
