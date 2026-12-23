// Run the pinned Desktop merge functions on an in-memory conversation.
// No network, real user state or Desktop installation is required.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';
import { compareGroupRetries } from './upstream-group-retries.mjs';
import { compareRanges } from './upstream-ranges.mjs';
import { compareDelivery } from './upstream-delivery.mjs';
import { compareProfiles } from './upstream-profiles.mjs';

const project = fileURLToPath(new URL('../', import.meta.url));
const candidate = process.argv[2] === '--candidate';
const root = candidate ? process.argv[4] + '/' : project;
const tag = candidate ? process.argv[3] : readFileSync(project + 'Tools/upstream-desktop.txt', 'utf8').trim();
assert.match(tag, /^v\d+\.\d+\.\d+$/);
const fixture = root + 'Verification/System/storage-merge.json';
function git(...args) {
  return execFileSync('git', ['-C', project + 'Signal-Desktop', ...args], { encoding: 'utf8' });
}
const commit = candidate ? git('rev-parse', tag + '^{commit}').trim() : '6f9c4d712cef2cce9058d0427c1cf782a5e2953e';
assert.equal(git('rev-parse', tag + '^{commit}').trim(), commit, 'Review the Desktop pin before refreshing the fixture');
if (process.env.SEREIN_GROUP_RETRIES) await compareGroupRetries(git, commit, process.env.SEREIN_GROUP_RETRIES);
const ops = git('show', commit + ':ts/services/storageRecordOps.preload.ts');
compareDelivery({ git, tag, commit, root, candidate });
if (process.argv[2] === '--write-delivery') process.exit(0);
compareRanges({ git, tag, commit, root, candidate });
if (process.argv[2] === '--write-ranges') process.exit(0);
compareProfiles({ git, tag, commit, root, candidate });
if (process.argv[2] === '--write-profiles') process.exit(0);
const model = git('show', commit + ':ts/models/conversations.preload.ts');
function extract(text, start, end) {
  const first = text.indexOf(start);
  const last = text.indexOf(end, first + start.length);
  assert.ok(first >= 0 && last > first, start);
  return text.slice(first, last);
}
const request = extract(ops, 'async function applyMessageRequestState(', 'type RecordClassObject');
const group = extract(ops, 'export async function mergeGroupV2Record(', 'export async function mergeContactRecord(');
const contact = extract(ops, 'export async function mergeContactRecord(', 'export async function mergeAccountRecord(');
const respond = extract(model, '  async applyMessageRequestResponse(', '  async joinGroupV2ViaLinkAndMigrate(');
const share = extract(model, '  enableProfileSharing(', '  hasDraft(');
const mute = extract(model, '  setMuteExpiration(', '  isMuted(');
const noop = () => {};
const context = {
  Proto: { SyncMessage: { MessageRequestResponse: { Type: { ACCEPT: 1, DELETE: 2, BLOCK: 3, SPAM: 5, BLOCK_AND_SPAM: 6, BLOCK_AND_DELETE: 4 } } },
           GroupV2Record: { StorySendMode: { DEFAULT: 0 } } },
  StorySendMode: { IfActive: 'IfActive' },
  MessageRequestResponseSource: { STORAGE_SERVICE: 'storage', LOCAL: 'local' },
  MessageRequestResponseEvent: { UNBLOCK: 1, BLOCK: 2 },
  // These inputs use the unmuted sentinel and one ordinary future date.
  MuteExpiration: { UNMUTED: 0, fromProto: Number },
  log: { info: noop }, drop: noop, dropNull: x => x, toNumber: Number,
  logRecordChanges: () => [], toGroupV2Record: noop, fromOptionalBool: noop,
  resolveLegacyNotifyForMentionsIfMuted: () => ({}), redactExtendedStorageID: noop,
  getGroupV2Conversation: () => context.chat, Bytes: { isNotEmpty: () => false },
  applyAvatarColor: noop, addUnknownFieldsToConversation: noop, isGroupV1: () => false,
  itemStorage: { get: () => true, user: { getOurServiceIdKind: () => 0 } }, waitThenMaybeUpdateGroup: noop,
  window: { ConversationController: {
    maybeMergeContacts: () => ({ conversation: context.chat }), areWePrimaryDevice: () => false,
  } },
  fromAciUuidBytesOrString: (_, aci) => aci, fromPniUuidBytesOrUntaggedString: noop,
  ServiceIdKind: { Unknown: 0 }, isReservedServiceId: () => false, isAciString: () => true,
  signalProtocolStore: { getIdentityRecord: noop }, normalizeProfileName: noop, toContactRecord: noop,
};
const adapter = `
class Conversation {
  constructor(attributes) { this.attributes = attributes; }
  get(name) { return this.attributes[name]; }
  set(values) { Object.assign(this.attributes, values); }
  isBlocked() { return this.get('blocked'); }
  block() { this.set({ blocked: true }); }
  unblock() { this.set({ blocked: false }); }
  getAccepted() { return this.get('profileSharing'); }
  getServiceId() { return '00000000-0000-4000-8000-000000000010'; }
  updateUsername() {}
  restoreContact() {}
  setRegistered() {}
  idForLogging() { return 'test'; }
  addMessageRequestResponseEventMessage() {}
  handleReadAndDownloadAttachments() {}
  startMuteTimer() {}
  captureChange() { this.set({ needsStorageServiceSync: true }); }
  destroyMessages() { this.set({ destroyed: true }); }
  updateLastMessage() {}
  maybeRemoveUniversalTimer() {}
  addSingleMessage() {}
  throttledUpdateUnread() {}
  safeGetVerified() { return this.get('verified'); }
  ${extract(model, '  async updateExpirationTimer(', '  async terminateGroup(')}
  ${extract(model, '  getExpireTimerVersion()', '  // Set of items to captureChanges')}
  #promotePendingMember() { throw Error('unexpected group mutation'); }
  ${respond}
  ${share}
  ${mute}
}
${request}
${extract(ops, 'function fromRecordVerified(', 'function toOptionalBool(')}
${group.replace("export async", "async")}
${contact.replace("export async", "async")}
({ Conversation, mergeGroupV2Record, mergeContactRecord })
`;
const api = vm.runInNewContext(stripTypeScriptTypes(adapter), context);
const future = 4102444800000;
const rows = [];
for (let incoming = 0; incoming < 16; incoming++) {
  for (let local = 0; local < 32; local++) {
    const initial = {
      blocked: !!(local & 1), profileSharing: !!(local & 2), isArchived: !!(local & 4),
      muteExpiresAt: local & 8 ? future : 0, needsStorageServiceSync: !!(local & 16),
      messageRequestResponseType: 5,
    };
    const record = {
      blocked: !!(incoming & 1), whitelisted: !!(incoming & 2),
      archived: !!(incoming & 4), mutedUntilTimestamp: BigInt(incoming & 8 ? future : 0),
    };
    function project(a) {
      return [a.blocked, a.profileSharing, a.isArchived, a.muteExpiresAt,
              a.needsStorageServiceSync, a.messageRequestResponseType].map(Number);
    }
    context.chat = new api.Conversation({ ...initial });
    await api.mergeGroupV2Record('next', 9, { ...record, masterKey: new Uint8Array(32) });
    const result = project(context.chat.attributes);
    if (local === 0) rows.push(result);
    else assert.deepEqual(result, rows[incoming], 'Desktop merge depends on local state');
    context.chat = new api.Conversation({ ...initial });
    await api.mergeContactRecord('next', 9, { ...record, aci: context.chat.getServiceId(),
      profileKey: new Uint8Array(), identityKey: new Uint8Array() });
    assert.deepEqual(project(context.chat.attributes), result, 'Contact and group results diverged');
  }
}
const output = JSON.stringify({ tag, commit, rows }) + '\n';
if (candidate || process.argv[2] === '--write') writeFileSync(fixture, output, {flag: candidate ? 'wx' : 'w'});
else assert.equal(output, readFileSync(fixture, 'utf8'));
console.log('Desktop merge matched 512 group and 512 contact cases across 16 incoming records');

// The same pinned TypeScript bodies and conversation adapter feed the
// decision fixtures. Test backends only supply I/O and protocol values.
const { compareDecisions } = await import('./upstream-decisions.mjs');
await compareDecisions({ api, context, git, extract, tag, commit, root });
