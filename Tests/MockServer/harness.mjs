// SignalSafe integration-test harness around Signal's mock server: upstream's in-tree
// Signal-Desktop/packages/mock-server (the server Signal Desktop's own ts/test-mock suite
// uses), built into .mock-server by Tools/build-mock-server.sh.
//
// Protocol: one JSON object per line.
//   stdout first line:  {"event":"ready", port, certificateAuthority, serverTrustRoots, serverPublicParams, phone, alice}
//   stdin:  {"id":N, "cmd":..., ...args}      stdout: {"id":N, "ok":true, "result":...} | {"id":N, "ok":false, "error":...}
// The process exits when stdin closes.

import { createInterface } from 'node:readline';
import https from 'node:https';
import http from 'node:http';
import net from 'node:net';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createRequire } from 'node:module';
import { Server, StorageState, loadCertificates, Proto, EMPTY_DATA_MESSAGE, ReceiptType, ServiceIdKind, Group } from '@signalapp/mock-server';
import { Router } from '@signalapp/mock-server/src/server/ws/router.js';
// The exact libsignal-client instance the mock server itself loaded.
const libsignal = createRequire(import.meta.resolve('@signalapp/mock-server'))('@signalapp/libsignal-client');
const { DecryptionErrorMessage, PlaintextContent, CiphertextMessageType, ServiceId, PublicKey, Fingerprint } = libsignal;
const { GroupSecretParams, GroupMasterKey, CallLinkSecretParams } = createRequire(import.meta.resolve('@signalapp/mock-server'))('@signalapp/libsignal-client/zkgroup');


// ts/util/logPadSize.std.ts
const logPadSize = (size) => Math.max(541, Math.floor(1.05 ** Math.ceil(Math.log(size) / Math.log(1.05))));
const log = (...a) => process.stderr.write(a.join(' ') + '\n');
const out = (o) => process.stdout.write(JSON.stringify(o, (_, v) => (typeof v === 'bigint' ? Number(v) : v)) + '\n');

const certs = await loadCertificates();
// This fixture issues credentials with one set of generic server parameters. Require
// Desktop's version negotiation so a client asking for legacy credentials cannot pass here.
const post = Router.prototype.post;
Router.prototype.post = function (path, handler) {
  if (path === '/v1/call-link/create-auth') {
    return post.call(this, path, (params, body, headers, query) =>
      query?.v101 === 'true' ? handler(params, body, headers, query) : [400, { error: 'Expected v101=true' }]);
  }
  return post.call(this, path, handler);
};
const cdn3Path = mkdtempSync(join(tmpdir(), 'signalsafe-cdn3-'));
process.on('exit', () => { try { rmSync(cdn3Path, { recursive: true, force: true }); } catch {} });
// A client may cut a response off (Serein does, when a download is larger than its pointer allows).
// The mock's file handler then either sends a 500 after the headers, and that error gets out, or
// never closes its file, which Node reports when it collects it. Both would end this process.
// Any other error still does.
process.on('uncaughtException', (e) => {
  const cutOff = e?.code === 'ERR_HTTP2_HEADERS_SENT'
    || (e?.code === 'ERR_INVALID_STATE' && /^A FileHandle object was closed during garbage collection/.test(e.message));
  if (cutOff) return log('harness: a client cut a response off');
  log(e?.stack ?? String(e));
  process.exit(1);
});
const server = new Server({ cdn3Path });
await server.listen(0);
// Signal's server answers a chat connection with a wrong password (or of an unlinked device)
// with 403 in the handshake; the mock completes the handshake and then closes the socket.
const [openSocket] = server.https.listeners('connect');
server.https.removeListener('connect', openSocket);
server.https.on('connect', async (req, res) => {
  const basic = /^Basic (.+)$/.exec(req.headers.authorization ?? '');
  if (req.method === 'CONNECT' && basic) {
    const text = Buffer.from(basic[1], 'base64').toString();
    const colon = text.indexOf(':');
    if (!(await server.auth(text.slice(0, colon), text.slice(colon + 1)))) {
      res.writeHead(403, { 'x-signal-timestamp': String(Date.now()) });
      res.end();
      return;
    }
  }
  openSocket(req, res);
});
const { port } = server.address();
// alice first, so the phone's contact-sync blob can list her (as in Desktop's test bootstrap).
const alice = await server.createPrimaryDevice({ profileName: 'Alice' });
const phone = await server.createPrimaryDevice({ profileName: 'Phone', contacts: [alice] });
let desktop = null;  // the linked device under test
let lastStorageState = null;
let previewProxy = null, previewRoutes = {}, previewConnects = [], previewRequests = [];
// A phone-side storage write on top of the server's current state (the desktop may have
// written since), deleting the keys it replaces.
async function phoneStorageWrite(change) {
  const base = (await phone.getStorageState()) ?? lastStorageState;
  const next = await phone.setStorageState(change(base), base);
  lastStorageState = next;
  return next;
}

const accounts = { phone, alice };
const groups = new Map();   // id → mock Group (latest revision seen by the harness)

// PrimaryDevice has no queue for typing indicators, and its message/receipt queues report the
// *inner* message type of a sealed-sender envelope. Both are recorded from its decrypt step:
// the outermost decrypt call sees the envelope type as delivered by the server.
const typingQueues = new Map();
const outerTypes = new Map();  // name -> { message: [], receipt: [] }, FIFO in queue order
function instrumentTyping(name, primary) {
  const queue = [];
  const outer = { message: [], receipt: [], call: [] };
  typingQueues.set(name, queue);
  outerTypes.set(name, outer);
  const decrypt = primary.decrypt.bind(primary);
  let depth = 0;
  primary.decrypt = async (...args) => {
    const envelopeType = args[2];
    depth += 1;
    let result;
    try { result = await decrypt(...args); } finally { depth -= 1; }
    if (depth > 0) return result;
    const c = result?.content?.content;
    if (c?.typingMessage) {
      queue.push({ source: result.unsealedSource?.aci, action: c.typingMessage.action, timestamp: Number(c.typingMessage.timestamp), envelopeType });
    }
    if (c?.callMessage?.opaque?.data) outer.call.push({ data: b64(c.callMessage.opaque.data), envelopeType, source: result.unsealedSource?.aci });
    if (c?.dataMessage) outer.message.push(envelopeType);
    if (c?.receiptMessage) outer.receipt.push(envelopeType);
    return result;
  };
}
instrumentTyping('phone', phone);
instrumentTyping('alice', alice);

const withTimeout = (promise, ms, what) =>
  Promise.race([promise, new Promise((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${what}`)), ms))]);
const b64 = (bytes) => (bytes == null ? null : Buffer.from(bytes).toString('base64'));
const aciFromBinary = (bytes) => (bytes?.length ? ServiceId.parseFromServiceIdBinary(Buffer.from(bytes)).getServiceIdString() : null);
const summarizeSync = (sync) => {
  const c = sync.content ?? {};
  const kind = Object.keys(c).find((k) => c[k] != null)
    ?? (sync.read?.length ? 'read' : sync.viewed?.length ? 'viewed' : sync.stickerPackOperation?.length ? 'stickerPackOperation' : 'empty');
  const out = { kind };
  if (sync.stickerPackOperation?.length) {
    out.stickerPackOperation = sync.stickerPackOperation.map((o) => ({
      packId: Buffer.from(o.packId).toString('hex'), packKey: b64(o.packKey), type: o.type === Proto.SyncMessage.StickerPackOperation.Type.INSTALL ? 'install' : 'remove' }));
  }
  if (sync.read?.length) out.read = sync.read.map((r) => ({ senderAci: aciFromBinary(r.senderAciBinary) ?? r.senderAci, timestamp: Number(r.timestamp) }));
  if (sync.viewed?.length) out.viewed = sync.viewed.map((r) => ({ senderAci: aciFromBinary(r.senderAciBinary) ?? r.senderAci, timestamp: Number(r.timestamp) }));
  if (c.sent) {
    out.sent = {
      destination: aciFromBinary(c.sent.destinationServiceIdBinary) ?? c.sent.destinationServiceId,
      timestamp: Number(c.sent.timestamp),
      body: c.sent.message?.body ?? null,
      ...groupProjection(c.sent.message),
      isViewOnce: !!c.sent.message?.isViewOnce,
      attachmentCount: c.sent.message?.attachments?.length ?? 0,
      sticker: c.sent.message?.sticker ? { packId: Buffer.from(c.sent.message.sticker.packId).toString('hex'), stickerId: c.sent.message.sticker.stickerId } : null,
      unidentified: (c.sent.unidentifiedStatus ?? []).map((u) => u.unidentified === true),
      storyText: c.sent.storyMessage?.attachment?.textAttachment?.text ?? null,
      storyRecipients: (c.sent.storyMessageRecipients ?? []).map((r) => ({
        serviceId: aciFromBinary(r.destinationServiceIdBinary) ?? r.destinationServiceId, lists: r.distributionListIds ?? [],
        isAllowedToReply: r.isAllowedToReply === true })),
      storyContext: c.sent.message?.storyContext ? Number(c.sent.message.storyContext.sentTimestamp) : null,
    };
  }
  if (c.request) out.requestType = c.request.type;
  if (c.deleteForMe) out.deleteForMe = { messageCounts: (c.deleteForMe.messageDeletes ?? []).map((d) => (d.messages ?? []).length) };
  if (c.callEvent) {
    out.callEvent = { conversationId: b64(c.callEvent.conversationId), callId: String(c.callEvent.callId), type: c.callEvent.type,
      direction: c.callEvent.direction, event: c.callEvent.event, timestamp: Number(c.callEvent.timestamp) };
  }
  if (c.callLinkUpdate) out.callLinkUpdate = { rootKey: b64(c.callLinkUpdate.rootKey), adminPasskey: c.callLinkUpdate.adminPasskey ? b64(c.callLinkUpdate.adminPasskey) : null };
  if (c.callLogEvent) out.callLogEvent = { type: c.callLogEvent.type, timestamp: Number(c.callLogEvent.timestamp) };
  return out;
};

// Specs → DataMessage fields; a target author is an account name or an ACI string.
const aciBin = (x) => (x == null ? null : accounts[x] ? Buffer.from(accounts[x].device.aciRawUuid) : Buffer.from(String(x).replace(/-/g, ''), 'hex'));
function buildDataMessage(spec, timestamp) {
  const m = { ...dataMessage(spec.body ?? '', timestamp) };
  if (spec.groupId) {
    const g = groups.get(spec.groupId);
    m.groupV2 = { masterKey: g.masterKey, revision: g.revision, groupChange: null };
  }
  const T = (t) => BigInt(t);
  if (spec.reaction) m.reaction = { emoji: spec.reaction.emoji ?? null, remove: !!spec.reaction.remove, targetAuthorAci: null,
    targetAuthorAciBinary: aciBin(spec.reaction.targetAuthor), targetSentTimestamp: T(spec.reaction.targetSentTimestamp) };
  if (spec.delete) m.delete = { targetSentTimestamp: T(spec.delete.targetSentTimestamp) };
  if (spec.adminDelete) m.adminDelete = { targetAuthorAciBinary: aciBin(spec.adminDelete.targetAuthor), targetSentTimestamp: T(spec.adminDelete.targetSentTimestamp) };
  if (spec.pollCreate) m.pollCreate = { question: spec.pollCreate.question, allowMultiple: !!spec.pollCreate.allowMultiple, options: spec.pollCreate.options };
  if (spec.pollVote) m.pollVote = { targetAuthorAciBinary: aciBin(spec.pollVote.targetAuthor), targetSentTimestamp: T(spec.pollVote.targetSentTimestamp),
    optionIndexes: spec.pollVote.optionIndexes, voteCount: spec.pollVote.voteCount };
  if (spec.pollTerminate) m.pollTerminate = { targetSentTimestamp: T(spec.pollTerminate.targetSentTimestamp) };
  if (spec.pinMessage) m.pinMessage = { targetAuthorAciBinary: aciBin(spec.pinMessage.targetAuthor), targetSentTimestamp: T(spec.pinMessage.targetSentTimestamp),
    pinDuration: spec.pinMessage.seconds ? { pinDurationSeconds: spec.pinMessage.seconds } : { pinDurationForever: true } };
  if (spec.unpinMessage) m.unpinMessage = { targetAuthorAciBinary: aciBin(spec.unpinMessage.targetAuthor), targetSentTimestamp: T(spec.unpinMessage.targetSentTimestamp) };
  if (spec.quote) m.quote = { id: T(spec.quote.id), authorAci: null, authorAciBinary: aciBin(spec.quote.author), text: spec.quote.text ?? null,
    groupId: spec.quote.groupId ? Buffer.from(spec.quote.groupId, 'base64') : null,
    attachments: (spec.quote.attachments ?? []).map((a) => ({ contentType: a.contentType ?? null, fileName: a.fileName ?? null, thumbnail: null })),
    bodyRanges: [], type: 0 };
  if (spec.isViewOnce) m.isViewOnce = true;
  if (spec.groupCallUpdate) { m.body = null; m.groupCallUpdate = { eraId: spec.groupCallUpdate.eraId ?? null }; }
  if (spec.contact) m.contact = [{ name: spec.contact.name ?? null, organization: spec.contact.organization ?? null, avatar: null,
    number: (spec.contact.number ?? []).map((n) => ({ value: n.value, type: n.type ?? 1, label: n.label ?? null })), email: [], address: [],
    aciBinary: aciBin(spec.contact.aci), note: spec.contact.note ?? null }];
  if (spec.expireTimer != null) { m.expireTimer = spec.expireTimer; m.expireTimerVersion = spec.expireTimerVersion ?? 1; }
  if (spec.flags != null) m.flags = spec.flags;
  return m;
}
const contactSummary = (c) => ({ givenName: c.name?.givenName ?? null, familyName: c.name?.familyName ?? null, organization: c.organization ?? null,
  number: (c.number ?? []).map((n) => ({ value: n.value ?? null, type: n.type ?? null })), note: c.note ?? null,
  aci: c.aciBinary?.length === 16 ? Buffer.from(c.aciBinary).toString('hex').replace(/(.{8})(.{4})(.{4})(.{4})(.{12})/, '$1-$2-$3-$4-$5') : null,
  avatar: c.avatar?.avatar ? { contentType: c.avatar.avatar.contentType ?? null, size: c.avatar.avatar.size ?? null, isProfile: !!c.avatar.isProfile } : null });
const groupProjection = (data) => data?.groupV2 ? {
  groupRevision: Number(data.groupV2.revision),
  groupChange: b64(data.groupV2.groupChange),
  groupMaster: b64(data.groupV2.masterKey),
  groupProfile: !!data.profileKey?.length,
} : {};

const summarizeData = (d) => ({
  ...groupProjection(d),
  contact: (d.contact ?? []).map(contactSummary),
  reaction: d.reaction ? { emoji: d.reaction.emoji ?? null, remove: !!d.reaction.remove, targetSentTimestamp: Number(d.reaction.targetSentTimestamp),
    targetAuthor: aciFromBinary(d.reaction.targetAuthorAciBinary) } : null,
  delete: d.delete ? { targetSentTimestamp: Number(d.delete.targetSentTimestamp) } : null,
  adminDelete: d.adminDelete ? { targetSentTimestamp: Number(d.adminDelete.targetSentTimestamp), targetAuthor: aciFromBinary(d.adminDelete.targetAuthorAciBinary) } : null,
  pollCreate: d.pollCreate ? { question: d.pollCreate.question, options: d.pollCreate.options, allowMultiple: !!d.pollCreate.allowMultiple } : null,
  pollVote: d.pollVote ? { optionIndexes: d.pollVote.optionIndexes, voteCount: d.pollVote.voteCount, targetSentTimestamp: Number(d.pollVote.targetSentTimestamp) } : null,
  pollTerminate: d.pollTerminate ? { targetSentTimestamp: Number(d.pollTerminate.targetSentTimestamp) } : null,
  pinMessage: d.pinMessage ? { targetSentTimestamp: Number(d.pinMessage.targetSentTimestamp) } : null,
  unpinMessage: d.unpinMessage ? { targetSentTimestamp: Number(d.unpinMessage.targetSentTimestamp) } : null,
  quote: d.quote ? { id: Number(d.quote.id), author: aciFromBinary(d.quote.authorAciBinary), text: d.quote.text ?? null,
    groupId: d.quote.groupId ? b64(d.quote.groupId) : null,
    attachments: (d.quote.attachments ?? []).map((a) => ({ contentType: a.contentType ?? null, fileName: a.fileName ?? null, hasThumbnail: !!a.thumbnail })) } : null,
  requiredProtocolVersion: d.requiredProtocolVersion ?? 0,
  isViewOnce: !!d.isViewOnce, expireTimer: d.expireTimer ?? null, expireTimerVersion: d.expireTimerVersion ?? null, flags: d.flags ?? null,
});
const account = (name) => {
  const a = accounts[name ?? 'alice'];
  if (!a) throw new Error(`unknown account ${name}`);
  return a;
};
const wrap = (content) => ({ content, senderKeyDistributionMessage: null, pniSignatureMessage: null });
const dataMessage = (body, timestamp) => ({ ...EMPTY_DATA_MESSAGE, body, groupV2: null, timestamp: BigInt(timestamp) });
const needDesktop = () => {
  if (!desktop) throw new Error('not linked yet');
  return desktop;
};

// Link and sync: what the phone's next provisioning offers (setLinkAndSync).
let pendingTransferArchive = null;

// The phone backs `plaintext` up to the paid media tier as a primary does: its backup id and key
// registered, the attachment uploaded to the transit tier, then copied to the media tier (the
// mock re-encrypts it there under the media root key's layer) and the transit copy removed.
async function backupMediaForPhone(plaintext) {
  const { AccountEntropyPool, BackupKey } = mockRequire('@signalapp/libsignal-client/dist/AccountKeys.js');
  const zk = mockRequire('@signalapp/libsignal-client/zkgroup');
  const aci = libsignal.Aci.parseFromServiceIdString(phone.device.aci);
  const backupKey = AccountEntropyPool.deriveBackupKey(phone.accountEntropyPool);
  const context = zk.BackupAuthCredentialRequestContext.create(backupKey.serialize(), phone.device.aci);
  const request = context.getRequest().serialize();
  await server.setBackupId(phone.device, { messagesBackupAuthCredentialRequest: request, mediaBackupAuthCredentialRequest: request });
  const day = Math.floor(Date.now() / 86_400_000) * 86_400;
  const { media } = await server.getBackupCredentials(phone.device, { from: day, to: day });
  const params = new zk.GenericServerPublicParams(Buffer.from(certs.backupServerPublicParams, 'base64'));
  const credential = context.receive(new zk.BackupAuthCredentialResponse(Buffer.from(media[0].credential, 'base64')), media[0].redemptionTime,
    zk.BackupCredentialType.Media, params);
  const presentation = credential.present(params).serialize();
  const signing = backupKey.deriveEcKey(aci);
  const signed = { presentation, presentationSignature: signing.sign(presentation) };
  await server.setBackupKey(signed, { backupIdPublicKey: signing.getPublicKey().serialize() });
  // The attachment as sent (transit tier).
  const keys = crypto.randomBytes(64), iv = crypto.randomBytes(16);
  const padded = Buffer.concat([plaintext, Buffer.alloc(logPadSize(plaintext.length) - plaintext.length)]);
  const cipher = crypto.createCipheriv('aes-256-cbc', keys.subarray(0, 32), iv);
  const body = Buffer.concat([iv, cipher.update(padded), cipher.final()]);
  const blob = Buffer.concat([body, crypto.createHmac('sha256', keys.subarray(32)).update(body).digest()]);
  const cdnKey = crypto.randomUUID();
  await server.storeAttachmentOnCdn(3, cdnKey, blob);
  // Its media id and layer keys, from the media root key (upstream deriveBackupMediaKeyMaterial).
  const plaintextHash = crypto.createHash('sha256').update(plaintext).digest();
  const root = new BackupKey(Buffer.from(phone.mediaRootBackupKey));
  const mediaId = root.deriveMediaId(Buffer.concat([plaintextHash, keys]).toString('hex'));
  const material = root.deriveMediaEncryptionKey(mediaId);
  const [result] = (await server.backupMediaBatch(signed, { items: [{ sourceAttachment: { cdn: 3, key: cdnKey }, objectLength: blob.length,
    mediaId: Buffer.from(mediaId).toString('base64url'), hmacKey: Buffer.from(material.subarray(0, 32)),
    encryptionKey: Buffer.from(material.subarray(32, 64)) }] })).responses;
  if (typeof result.result !== 'object') throw new Error(`backupMediaBatch: ${JSON.stringify(result)}`);
  rmSync(join(cdn3Path, 'attachments', cdnKey), { force: true });
  return { key: keys, plaintextHash };
}

const commands = {
  async provision({ url }) {
    const pending = await server.waitForProvision();
    desktop = await pending.complete({ provisionURL: url, primaryDevice: phone });
    if (pendingTransferArchive) {
      await server.provideTransferArchive(desktop, pendingTransferArchive);
      pendingTransferArchive = null;
    }
    // mock-server keeps one of the two (ACI, PNI) entries of its link-time bookkeeping, and
    // then refuses the device's next upload of one-time keys for that identity ("Duplicate
    // service id kind") although it has stored them. Linking is over: drop what is left.
    server.provisionResultQueueByKey.clear();
    // As Signal Desktop's test bootstrap does: the phone and each contact open a session
    // to the new device from one of its uploaded one-time keys.
    await phone.addSingleUseKey(desktop, await desktop.popSingleUseKey());
    await alice.addSingleUseKey(desktop, await desktop.popSingleUseKey(ServiceIdKind.ACI), ServiceIdKind.ACI);
    return { deviceId: desktop.deviceId, aci: desktop.aci, pni: desktop.pni ?? null, number: desktop.number ?? null };
  },
  // Server-side view of the linked device's uploaded keys.
  async keyCounts() {
    const d = needDesktop();
    return {
      aci: { preKeys: await d.getPreKeyCount(ServiceIdKind.ACI), kyberPreKeys: await d.getKyberPreKeyCount(ServiceIdKind.ACI) },
      pni: d.pni ? { preKeys: await d.getPreKeyCount(ServiceIdKind.PNI), kyberPreKeys: await d.getKyberPreKeyCount(ServiceIdKind.PNI) } : null,
    };
  },
  async sendText({ from, text, timestamp, sealed = false, distributionId, withProfileKey = false }) {
    await account(from).sendText(needDesktop(), text, { timestamp, sealed, distributionId, withProfileKey });
    return {};
  },
  // Attachment v2 as upstream Desktop does it (ts/AttachmentCrypto.node.ts), written
  // independently here: zero padding to logPadSize, AES-256-CBC, HMAC-SHA256, SHA-256 digest.
  async fetchAndDecryptAttachment({ cdnKey, key, digest, size }) {
    const blob = readFileSync(join(cdn3Path, 'attachments', cdnKey));
    const keys = Buffer.from(key, 'base64');
    const aesKey = keys.subarray(0, 32), macKey = keys.subarray(32);
    if (!crypto.createHash('sha256').update(blob).digest().equals(Buffer.from(digest, 'base64'))) throw new Error('bad digest');
    const body = blob.subarray(0, blob.length - 32);
    if (!crypto.createHmac('sha256', macKey).update(body).digest().equals(blob.subarray(blob.length - 32))) throw new Error('bad mac');
    const decipher = crypto.createDecipheriv('aes-256-cbc', aesKey, body.subarray(0, 16));
    const padded = Buffer.concat([decipher.update(body.subarray(16)), decipher.final()]);
    return { plaintext: padded.subarray(0, size).toString('base64'), paddedLength: padded.length, logPadSize: logPadSize(size) };
  },
  // A sticker pack on CDN 0, encrypted as upstream's sticker creator does (encryptAttachmentV1
  // under HKDF(packKey, 0^32, "Sticker Pack")). `images` are base64; ids are their indexes.
  async createStickerPack({ images, emojis = [], title = 'Test pack', author = 'Harness', corruptSticker = null }) {
    const packId = crypto.randomBytes(16), packKey = crypto.randomBytes(32);
    const keys = Buffer.from(crypto.hkdfSync('sha256', packKey, Buffer.alloc(32), Buffer.from('Sticker Pack'), 64));
    const encrypt = (plaintext) => {
      const iv = crypto.randomBytes(16);
      const cipher = crypto.createCipheriv('aes-256-cbc', keys.subarray(0, 32), iv);
      const body = Buffer.concat([iv, cipher.update(plaintext), cipher.final()]);
      return Buffer.concat([body, crypto.createHmac('sha256', keys.subarray(32)).update(body).digest()]);
    };
    const stickers = images.map((_, id) => ({ id, emoji: emojis[id] ?? '🙂' }));
    const manifest = Proto.StickerPack.encode({ title, author, cover: stickers[0], stickers });
    const blobs = images.map((b, id) => {
      const blob = encrypt(Buffer.from(b, 'base64'));
      if (id === corruptSticker) blob[blob.length - 1] ^= 1;
      return blob;
    });
    await server.storeStickerPack({ id: packId, manifest: encrypt(Buffer.from(manifest)), stickers: blobs });
    return { packId: packId.toString('hex'), packKey: packKey.toString('base64') };
  },
  async sendSticker({ from = 'alice', packId, packKey, stickerId, data, contentType = 'image/webp', timestamp }) {
    const plaintext = Buffer.from(data, 'base64');
    const keys = crypto.randomBytes(64), iv = crypto.randomBytes(16);
    const padded = Buffer.concat([plaintext, Buffer.alloc(logPadSize(plaintext.length) - plaintext.length)]);
    const cipher = crypto.createCipheriv('aes-256-cbc', keys.subarray(0, 32), iv);
    const body = Buffer.concat([iv, cipher.update(padded), cipher.final()]);
    const blob = Buffer.concat([body, crypto.createHmac('sha256', keys.subarray(32)).update(body).digest()]);
    const digest = crypto.createHash('sha256').update(blob).digest();
    const cdnKey = crypto.randomUUID();
    await server.storeAttachmentOnCdn(3, cdnKey, blob);
    const message = { ...dataMessage('', timestamp), sticker: { packId: Buffer.from(packId, 'hex'), packKey: Buffer.from(packKey, 'base64'), stickerId,
      emoji: '🙂', data: { attachmentIdentifier: { cdnKey }, cdnNumber: 3, contentType, key: keys, digest, size: plaintext.length } } };
    await account(from).sendRaw(needDesktop(), wrap({ dataMessage: message }), { timestamp });
    return {};
  },
  async sendStickerPackSync({ packId, packKey, type }) {
    await phone.sendStickerPackSync({ packId: Buffer.from(packId, 'hex'), packKey: Buffer.from(packKey, 'base64'), type, timestamp: Date.now() });
    return {};
  },
  // A web site for link previews: an HTTPS server (preview-cert.pem, *.signalsafe.app, from the
  // mock CA) behind an HTTP CONNECT proxy that sends every tunnel to it and logs the targets.
  // `routes`: { "host/path": { status, headers, body (base64) } }.
  async setPreviewSite({ routes }) {
    previewRoutes = routes;
    if (!previewProxy) {
      const certsDir = join(import.meta.dirname, '.mock-server', 'certs');
      const site = https.createServer({ key: readFileSync(join(certsDir, 'key.pem')), cert: readFileSync(join(certsDir, 'preview-cert.pem')) }, (req, res) => {
        previewRequests.push({ host: req.headers.host, path: req.url, userAgent: req.headers['user-agent'] ?? null });
        const route = previewRoutes[`${(req.headers.host ?? '').split(':')[0]}${req.url}`];
        if (!route) { res.writeHead(404); res.end(); return; }
        res.writeHead(route.status ?? 200, route.headers ?? {});
        res.end(Buffer.from(route.body ?? '', 'base64'));
      });
      await new Promise((r) => site.listen(0, '127.0.0.1', r));
      const sitePort = site.address().port;
      previewProxy = http.createServer((req, res) => { res.writeHead(405); res.end(); });
      previewProxy.on('connect', (req, clientSocket, head) => {
        previewConnects.push(req.url);
        const upstream = net.connect(sitePort, '127.0.0.1', () => {
          clientSocket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
          upstream.write(head);
          upstream.pipe(clientSocket);
          clientSocket.pipe(upstream);
        });
        upstream.on('error', () => clientSocket.destroy());
        clientSocket.on('error', () => upstream.destroy());
      });
      await new Promise((r) => previewProxy.listen(0, '127.0.0.1', r));
    }
    return { proxyPort: previewProxy.address().port };
  },
  async previewLog() {
    const out = { connects: previewConnects, requests: previewRequests };
    previewConnects = []; previewRequests = [];
    return out;
  },
  async sendTextWithPreview({ from = 'alice', text, timestamp, previews }) {
    const message = { ...dataMessage(text, timestamp), preview: previews.map((p) => ({ url: p.url, title: p.title ?? null, description: p.description ?? null,
      date: p.date != null ? BigInt(p.date) : null, image: null })) };
    await account(from).sendRaw(needDesktop(), wrap({ dataMessage: message }), { timestamp });
    return {};
  },
  async sendDataMessage({ from = 'alice', timestamp, message }) {
    await account(from).sendRaw(needDesktop(), wrap({ dataMessage: buildDataMessage(message, timestamp) }), { timestamp });
    return {};
  },
  async sendEditMessage({ from = 'alice', timestamp, targetSentTimestamp, message }) {
    const editMessage = { targetSentTimestamp: BigInt(targetSentTimestamp), dataMessage: buildDataMessage(message, timestamp) };
    await account(from).sendRaw(needDesktop(), wrap({ editMessage }), { timestamp });
    return {};
  },
  // A SyncMessage from the phone: { sent: {timestamp, destination?, message?, editTarget?} } or any SyncMessage content as JSON.
  async phoneSync({ timestamp, sent = null, viewOnceOpen = null, deleteForMe = null, messageRequestResponse = null, verified = null,
                    callEvent = null, callLogEvent = null, callLinkUpdate = null }) {
    let content;
    if (callEvent) {
      const E = Proto.SyncMessage.CallEvent;
      content = { callEvent: { conversationId: Buffer.from(callEvent.conversationId, 'base64'), callId: BigInt(callEvent.callId),
        timestamp: BigInt(callEvent.timestamp), type: E.Type[callEvent.type], direction: E.Direction[callEvent.direction], event: E.Event[callEvent.event] } };
    } else if (callLogEvent) {
      content = { callLogEvent: { type: Proto.SyncMessage.CallLogEvent.Type[callLogEvent.type], timestamp: BigInt(callLogEvent.timestamp),
        conversationId: null, callId: callLogEvent.callId != null ? BigInt(callLogEvent.callId) : null } };
    } else if (callLinkUpdate) {
      content = { callLinkUpdate: { rootKey: Buffer.from(callLinkUpdate.rootKey, 'base64'),
        adminPasskey: callLinkUpdate.adminPasskey ? Buffer.from(callLinkUpdate.adminPasskey, 'base64') : null, type: 0 } };
    } else if (sent) {
      const s = { destinationServiceId: null, destinationServiceIdBinary: sent.destination ? aciBin(sent.destination) : null, timestamp: BigInt(sent.timestamp),
        expirationStartTimestamp: null, unidentifiedStatus: (sent.recipients ?? []).map(r => ({
          destinationServiceIdBinary: aciBin(r.id), destinationServiceId: null, unidentified: Boolean(r.sealed), destinationPniIdentityKey: null
        })), isRecipientUpdate: Boolean(sent.isRecipientUpdate), storyMessage: null, storyMessageRecipients: [], destinationE164: null };
      if (sent.editTarget != null) s.editMessage = { targetSentTimestamp: BigInt(sent.editTarget), dataMessage: buildDataMessage(sent.message, sent.timestamp) };
      else s.message = buildDataMessage(sent.message, sent.timestamp);
      content = { sent: s };
    } else if (viewOnceOpen) {
      content = { viewOnceOpen: { senderAci: null, senderAciBinary: aciBin(viewOnceOpen.sender), timestamp: BigInt(viewOnceOpen.timestamp) } };
    } else if (deleteForMe) {
      const conv = (c) => (c.groupId ? { threadGroupId: Buffer.from(c.groupId, 'base64') } : { threadServiceIdBinary: aciBin(c.serviceId) });
      const msg = (m) => ({ author: { authorServiceIdBinary: aciBin(m.author) }, sentTimestamp: BigInt(m.sentTimestamp) });
      content = { deleteForMe: {
        messageDeletes: (deleteForMe.messageDeletes ?? []).map((d) => ({ conversation: { identifier: conv(d.conversation) }, messages: d.messages.map(msg) })),
        conversationDeletes: (deleteForMe.conversationDeletes ?? []).map((d) => ({ conversation: { identifier: conv(d.conversation) },
          mostRecentMessages: d.mostRecentMessages.map(msg), mostRecentNonExpiringMessages: [], isFullDelete: !!d.isFullDelete })),
        localOnlyConversationDeletes: [], attachmentDeletes: [] } };
    } else if (messageRequestResponse) {
      const T = Proto.SyncMessage.MessageRequestResponse.Type;
      content = { messageRequestResponse: { threadAci: null, threadAciBinary: messageRequestResponse.thread ? aciBin(messageRequestResponse.thread) : null,
        groupId: messageRequestResponse.groupId ? Buffer.from(messageRequestResponse.groupId, 'base64') : null, type: T[messageRequestResponse.type] } };
    } else if (verified) {
      content = { verified: { destinationAci: null, destinationAciBinary: aciBin(verified.destination), identityKey: Buffer.from(verified.identityKey, 'base64'),
        state: Proto.Verified.State[verified.state], nullMessage: null } };
    }
    const syncMessage = { content, read: [], viewed: [], stickerPackOperation: [], padding: null };
    await phone.sendRaw(needDesktop(), wrap({ syncMessage }), { timestamp });
    return {};
  },
  async waitForEdit({ account: name = 'alice', timeout = 15000 }) {
    const e = await withTimeout(account(name).waitForEditMessage(), timeout, `edit to ${name}`);
    return { targetSentTimestamp: Number(e.editMessage.targetSentTimestamp), body: e.editMessage.dataMessage?.body ?? null,
      timestamp: Number(e.editMessage.dataMessage?.timestamp ?? 0) };
  },
  // `name`'s side of the safety number with another account (by ACI + identity key).
  async safetyNumber({ name = 'alice', otherAci, otherIdentityKey }) {
    const me = account(name);
    const f = Fingerprint.new(5200, 2, Buffer.from(me.device.aciRawUuid), me.publicKey, Buffer.from(otherAci.replace(/-/g, ''), 'hex'),
      PublicKey.deserialize(Buffer.from(otherIdentityKey, 'base64')));
    return { digits: f.displayableFingerprint().toString(), scannable: b64(f.scannableFingerprint().toBuffer()) };
  },
  async sendAttachment({ from, data, contentType, timestamp, fileName = null }) {
    const [sent] = await commands.sendAttachments({ from, timestamp, items: [{ data, contentType, fileName }] });
    return sent;
  },
  // One message with several attachments (an album): items [{ data (base64), contentType, fileName }].
  async sendAttachments({ from, items, timestamp, body = '' }) {
    const pointers = [], sent = [];
    for (const { data, contentType, fileName = null } of items) {
      const plaintext = Buffer.from(data, 'base64');
      const keys = crypto.randomBytes(64), iv = crypto.randomBytes(16);
      const padded = Buffer.concat([plaintext, Buffer.alloc(logPadSize(plaintext.length) - plaintext.length)]);
      const cipher = crypto.createCipheriv('aes-256-cbc', keys.subarray(0, 32), iv);
      const body = Buffer.concat([iv, cipher.update(padded), cipher.final()]);
      const blob = Buffer.concat([body, crypto.createHmac('sha256', keys.subarray(32)).update(body).digest()]);
      const digest = crypto.createHash('sha256').update(blob).digest();
      const cdnKey = crypto.randomUUID();
      await server.storeAttachmentOnCdn(3, cdnKey, blob);
      pointers.push({ attachmentIdentifier: { cdnKey }, cdnNumber: 3, contentType, key: keys, digest, size: plaintext.length, fileName });
      sent.push({ cdnKey, digest: digest.toString('base64') });
    }
    const message = { ...dataMessage(body, timestamp), attachments: pointers };
    await account(from).sendRaw(needDesktop(), wrap({ dataMessage: message }), { timestamp });
    return sent;
  },
  // Link and sync: the phone sends `ephemeralBackupKey` (base64) in its provision message, and
  // once the device is linked answers its transfer_archive request with `archive`
  // ({ cdn, key } or { error }).
  async setLinkAndSync({ ephemeralBackupKey = null, archive = null }) {
    phone.ephemeralBackupKey = ephemeralBackupKey ? Buffer.from(ephemeralBackupKey, 'base64') : undefined;
    pendingTransferArchive = archive;
    return {};
  },
  // Link and sync with a generated history: Alice's chat with `messages` incoming messages,
  // encrypted as a primary does (libsignal's MessageBackupKey for the phone's ACI), on CDN 3.
  async linkAndSyncHistory({ messages = 1000, mediaPhotos = [] }) {
    const { BackupKey } = mockRequire('@signalapp/libsignal-client/dist/AccountKeys.js');
    const { MessageBackupKey } = mockRequire('@signalapp/libsignal-client/dist/MessageBackup.js');
    const varint = (n) => { const b = []; let v = BigInt(n); do { let x = Number(v & 0x7Fn); v >>= 7n; if (v) x |= 0x80; b.push(x); } while (v); return Buffer.from(b); };
    const field = (no, value) => typeof value === 'number' || typeof value === 'bigint'
      ? Buffer.concat([varint(no << 3), varint(value)])
      : Buffer.concat([varint((no << 3) | 2), varint(value.length), value]);
    const msg = (...parts) => Buffer.concat(parts);
    const uuid = (s) => Buffer.from(s.replace(/-/g, ''), 'hex');
    const records = [];
    const now = Date.now();
    records.push(msg(field(1, 1), field(2, now), field(3, Buffer.from(phone.mediaRootBackupKey))));   // BackupInfo
    records.push(field(1, msg(field(1, crypto.randomBytes(32)), field(4, Buffer.from('Phone')),
      field(9, field(21, 200)))));                                                              // account (paid tier)
    records.push(field(2, msg(field(1, 1), field(5, Buffer.alloc(0)))));                          // recipient 1: self
    records.push(field(2, msg(field(1, 2), field(2, msg(field(1, uuid(alice.device.aci)), field(7, Buffer.alloc(0)),
      field(10, 1), field(11, Buffer.from('Alice')))))));                                           // recipient 2: Alice
    records.push(field(3, msg(field(1, 1), field(2, 2))));                                        // chat 1 with Alice
    for (let k = 0; k < messages; k += 1) {
      const at = now - (messages - k) * 60_000;
      const body = `History message ${k + 1} of ${messages}: ` + crypto.randomBytes(24).toString('base64');
      records.push(field(4, msg(field(1, 1), field(2, 2), field(3, at), field(8, msg(field(1, at + 1000), field(3, 1))),
        field(11, field(2, field(1, Buffer.from(body)))))));
    }
    // Photos only on the media tier (no transit copy): backed up by the phone first.
    for (const [k, b64] of mediaPhotos.entries()) {
      const plaintext = Buffer.from(b64, 'base64');
      const { key, plaintextHash } = await backupMediaForPhone(plaintext);
      const at = now - 1000 + k;
      const pointer = msg(field(4, Buffer.from('image/png')), field(13, msg(field(1, key), field(10, plaintextHash), field(3, plaintext.length),
        field(7, 3))));
      records.push(field(4, msg(field(1, 1), field(2, 2), field(3, at), field(8, msg(field(1, at + 500), field(3, 1))),
        field(11, field(3, field(1, pointer))))));
    }
    const plain = Buffer.concat(records.flatMap((r) => [varint(r.length), r]));
    const ephemeral = crypto.randomBytes(32);
    const backupKey = new BackupKey(ephemeral);
    const aci = libsignal.Aci.parseFromServiceIdString(phone.device.aci);
    const keys = new MessageBackupKey({ backupKey, backupId: backupKey.deriveBackupId(aci) });
    const iv = crypto.randomBytes(16);
    const cipher = crypto.createCipheriv('aes-256-cbc', Buffer.from(keys.aesKey), iv);
    const body = Buffer.concat([iv, cipher.update(zlib.gzipSync(plain)), cipher.final()]);
    const archive = Buffer.concat([body, crypto.createHmac('sha256', Buffer.from(keys.hmacKey)).update(body).digest()]);
    await server.storeAttachmentOnCdn(3, 'transfer-archive', archive);
    phone.ephemeralBackupKey = ephemeral;
    pendingTransferArchive = { cdn: 3, key: 'transfer-archive' };
    return { bytes: archive.length, plaintextBytes: plain.length };
  },
  // Arbitrary bytes on CDN 3 (forged or oversized blobs for the attachment rig).
  async putCdnBlob({ cdnKey, data }) {
    await server.storeAttachmentOnCdn(3, cdnKey, Buffer.from(data, 'base64'));
    return {};
  },
  // Groups v2 (the mock primary's group helpers).
  async createGroup({ by = 'alice', title, members = ['alice', 'phone'], link = null }) {
    const inviteLinkPassword = link ? crypto.randomBytes(16) : undefined;
    const addFromInviteLink = link === 'any' ? Proto.AccessControl.AccessRequired.ANY
      : link === 'admin' ? Proto.AccessControl.AccessRequired.ADMINISTRATOR : undefined;
    const group = await account(by).createGroup({ title, members: members.map(account), addFromInviteLink, inviteLinkPassword });
    groups.set(group.id, group);
    return { id: group.id, masterKey: group.masterKey.toString('base64'), revision: group.revision,
      inviteLinkPassword: inviteLinkPassword ? inviteLinkPassword.toString('base64') : null };
  },
  async sendGroupText({ from = 'alice', groupId, text, timestamp }) {
    await account(from).sendText(needDesktop(), text, { timestamp, group: groups.get(groupId) });
    return {};
  },
  async modifyGroupTimer({ by = 'alice', groupId, seconds, timestamp }) {
    const group = await account(by).modifyGroupDisappearingMessageTimer(groups.get(groupId), seconds,
      { timestamp, sendUpdateTo: [{ device: needDesktop() }] });
    groups.set(group.id, group);
    return { revision: group.revision };
  },
  // A group someone else (Desktop) created: looked up by its master key.
  async adoptGroup({ masterKey }) {
    const secretParams = GroupSecretParams.deriveFromMasterKey(new GroupMasterKey(Buffer.from(masterKey, 'base64')));
    const serverGroup = await server.getGroup(Buffer.from(secretParams.getPublicParams().serialize()));
    if (!serverGroup) throw new Error('group not found');
    const group = new Group({ secretParams, groupState: serverGroup.state });
    groups.set(group.id, group);
    return { id: group.id, revision: group.revision };
  },
  async groupState({ by = 'alice', groupId, wait = true }) {
    let group;
    if (wait) {
      group = await account(by).waitForGroupUpdate(groups.get(groupId));
    } else {
      const known = groups.get(groupId);
      const serverGroup = await server.getGroup(Buffer.from(known.publicParams.serialize()));
      group = new Group({ secretParams: known.secretParams, groupState: serverGroup.state });
    }
    groups.set(group.id, group);
    return {
      revision: group.revision, title: group.title,
      members: group.state.members.map((m) => group.decryptServiceId(m.userId)),
      pending: (group.state.membersPendingProfileKey ?? []).map((m) => group.decryptServiceId(m.member.userId)),
      requesting: (group.state.membersPendingAdminApproval ?? []).map((m) => group.decryptServiceId(m.userId)),
    };
  },
  async addAccount({ name, profileName }) {
    if (!accounts[name]) {
      accounts[name] = await server.createPrimaryDevice({ profileName: profileName ?? name });
      instrumentTyping(name, accounts[name]);
      // A session with the linked desktop, as alice gets one at link time.
      if (desktop) await accounts[name].addSingleUseKey(desktop, await desktop.popSingleUseKey(ServiceIdKind.ACI), ServiceIdKind.ACI);
    }
    return { aci: accounts[name].device.aci };
  },
  // GET /v2/config values (a null value turns the flag off).
  async setRemoteConfig({ values }) {
    for (const [key, value] of Object.entries(values)) {
      server.setRemoteConfig(key, value == null ? { enabled: false } : { enabled: true, value });
    }
  },
  // The phone removes the linked device: its password is refused from now on.
  async unlinkDesktop() {
    const device = needDesktop();
    const socket = server.webSockets.get(device);
    await phone.unlink(device);
    await server.removeDeviceByServiceId(device.aci, device.deviceId);
    socket?.close(4401);
  },
  // The linked device's password as the server has it.
  async setDesktopPassword({ password }) {
    server.setDeviceAuthPassword(desktop, password);
  },
  // What an account's current profile version holds on the server.
  async profileState({ name }) {
    const { aci } = account(name).device;
    const version = server.getCurrentProfileVersion(aci);
    const v1 = version == null ? undefined : server.getProfile(aci, version);
    return { version: version ?? null, hasV2: version != null && server.getProfileData(aci, version) != null,
             avatar: v1?.avatar ?? null, paymentAddress: v1?.paymentAddress ? b64(v1.paymentAddress) : null };
  },
  async accountInfo({ name }) {
    const a = account(name);
    return {
      aci: a.device.aci,
      number: a.device.number ?? null,
      profileName: a.profileName,
      profileKey: b64(a.profileKey.serialize()),
      identityKey: b64(a.publicKey.serialize()),
      devices: [a.device.deviceId, ...a.secondaryDevices.map((d) => d.deviceId)],
    };
  },
  // A retry request (DecryptionErrorMessage) the linked device sent to a mock account.
  async waitForDecryptionError({ account: name, timeout = 15000 }) {
    const e = await withTimeout(account(name).waitForDecryptionError(), timeout, `decryption error to ${name}`);
    return { timestamp: Number(e.timestamp), senderDevice: e.senderDevice, source: e.source?.aci ?? null, hasRatchetKey: e.ratchetKey != null };
  },
  // How many data messages the account has received that no waitForMessage has taken yet
  // (after a short settle time): for asserting that nothing was sent.
  async pendingMessages({ account: name, settle = 300 }) {
    await new Promise(resolve => setTimeout(resolve, settle));
    return { count: outerTypes.get(name).message.length };
  },
  // Messages a mock account received from the linked device.
  async waitForMessage({ account: name, timeout = 15000 }) {
    const e = await withTimeout(account(name).waitForMessage(), timeout, `message to ${name}`);
    return {
      body: e.body,
      source: e.source?.aci ?? null,
      sourceDevice: e.source?.deviceId ?? null,
      envelopeType: outerTypes.get(name).message.shift() ?? e.envelopeType,
      groupId: e.dataMessage.groupV2?.masterKey ? b64(e.dataMessage.groupV2.masterKey) : null,
      innerType: e.envelopeType,
      timestamp: Number(e.dataMessage.timestamp),
      profileKey: b64(e.dataMessage.profileKey),
      ...summarizeData(e.dataMessage),
      bodyRanges: (e.dataMessage.bodyRanges ?? []).map((r) => ({ start: r.start ?? 0, length: r.length ?? 0, mentionAci: r.associatedValue?.mentionAci || r.mentionAci || null,
        style: r.associatedValue?.style ?? r.style ?? null })),
      preview: (e.dataMessage.preview ?? []).map((p) => ({ url: p.url ?? null, title: p.title ?? null, description: p.description ?? null,
        date: p.date != null ? Number(p.date) : null,
        image: p.image ? { cdnKey: p.image.attachmentIdentifier?.cdnKey ?? null, key: b64(p.image.key), digest: b64(p.image.digest), size: p.image.size ?? null,
          contentType: p.image.contentType ?? null, width: p.image.width ?? null, height: p.image.height ?? null } : null })),
      sticker: e.dataMessage.sticker ? {
        packId: Buffer.from(e.dataMessage.sticker.packId).toString('hex'), packKey: b64(e.dataMessage.sticker.packKey), stickerId: e.dataMessage.sticker.stickerId,
        emoji: e.dataMessage.sticker.emoji ?? null,
        data: { cdnKey: e.dataMessage.sticker.data?.attachmentIdentifier?.cdnKey ?? null, contentType: e.dataMessage.sticker.data?.contentType ?? null,
          size: e.dataMessage.sticker.data?.size ?? null, key: b64(e.dataMessage.sticker.data?.key), digest: b64(e.dataMessage.sticker.data?.digest),
          width: e.dataMessage.sticker.data?.width ?? null, height: e.dataMessage.sticker.data?.height ?? null } } : null,
      attachments: (e.dataMessage.attachments ?? []).map((a) => ({
        cdnKey: a.attachmentIdentifier?.cdnKey ?? null, cdnNumber: a.cdnNumber ?? null, contentType: a.contentType ?? null, size: a.size ?? null,
        key: b64(a.key), digest: b64(a.digest), incrementalMac: b64(a.incrementalMac), chunkSize: a.chunkSize ?? null,
        fileName: a.fileName ?? null, width: a.width ?? null, height: a.height ?? null, blurHash: a.blurHash ?? null,
      })),
    };
  },
  // A text story from a contact (1:1, or to a group the harness knows).
  async sendStory({ from = 'alice', text, timestamp, allowsReplies = true, color = 4285041620, groupId }) {
    const sender = account(from);
    const group = groupId ? groups.get(groupId) : null;
    const storyMessage = {
      profileKey: sender.profileKey.serialize(),
      group: group ? { masterKey: group.masterKey, revision: group.revision, groupChange: null } : null,
      attachment: { textAttachment: { text, textStyle: 1, textForegroundColor: null, textBackgroundColor: null, preview: null, background: { color } } },
      allowsReplies, bodyRanges: [],
    };
    await sender.sendRaw(needDesktop(), wrap({ storyMessage }), { timestamp });
    return {};
  },
  async waitForStory({ account: name = 'alice', timeout = 15000 }) {
    const e = await withTimeout(account(name).waitForStory(), timeout, `story to ${name}`);
    const t = e.storyMessage.attachment?.textAttachment;
    return { text: t?.text ?? null, color: t?.background?.color ?? null, allowsReplies: e.storyMessage.allowsReplies === true,
      hasGroup: e.storyMessage.group != null, hasFile: e.storyMessage.attachment?.fileAttachment != null, envelopeType: e.envelopeType,
      source: e.source?.aci ?? null, previewUrl: t?.preview?.url ?? null, previewTitle: t?.preview?.title ?? null,
      previewHasImage: t?.preview?.image != null };
  },
  // A reply to one of our stories (storyContext), optionally a reaction.
  async sendStoryReply({ from = 'alice', storyAuthor, storyTimestamp, text = '', emoji, timestamp }) {
    const message = { ...dataMessage(text, timestamp), storyContext: { authorAci: null, authorAciBinary: aciBin(storyAuthor), sentTimestamp: BigInt(storyTimestamp) } };
    if (emoji) message.reaction = { emoji, remove: false, targetAuthorAci: null, targetAuthorAciBinary: aciBin(storyAuthor), targetSentTimestamp: BigInt(storyTimestamp) };
    await account(from).sendRaw(needDesktop(), wrap({ dataMessage: message }), { timestamp });
    return {};
  },
  async waitForReceipt({ account: name, timeout = 15000 }) {
    const e = await withTimeout(account(name).waitForReceipt(), timeout, `receipt to ${name}`);
    const type = { [Proto.ReceiptMessage.Type.DELIVERY]: 'delivery', [Proto.ReceiptMessage.Type.READ]: 'read', [Proto.ReceiptMessage.Type.VIEWED]: 'viewed' }[e.receiptMessage.type];
    return {
      type, timestamps: (e.receiptMessage.timestamp ?? []).map(Number), source: e.source?.aci ?? null,
      envelopeType: outerTypes.get(name).receipt.shift() ?? e.envelopeType, innerType: e.envelopeType,
    };
  },
  async receiptQueueSize({ account: name }) {
    return { size: account(name).getReceiptQueueSize() };
  },
  async waitForSyncMessage({ account: name = 'phone', kind, timeout = 15000 }) {
    const e = await withTimeout(account(name).waitForSyncMessage((entry) => !kind || summarizeSync(entry.syncMessage).kind === kind), timeout, `sync ${kind ?? ''}`);
    return { source: e.source?.aci ?? null, sourceDevice: e.source?.deviceId ?? null, ...summarizeSync(e.syncMessage) };
  },
  // The upstream mock only serves group peeks. Keep call-link roster
  // checks on loopback with the same test CA and no live credentials.
  async callLinkRosterSite({ roomId, members }) {
    const certs = join(import.meta.dirname, '.mock-server', 'certs');
    const site = https.createServer({ key: readFileSync(join(certs, 'key.pem')), cert: readFileSync(join(certs, 'cert.pem')) }, (req, res) => {
      if (req.method !== 'GET' || req.headers['x-room-id'] !== roomId ||
          req.headers.authorization !== 'Bearer auth.AQID') {
        res.writeHead(403).end();
        return;
      }
      if (req.url === '/redirect/v2/conference/participants') {
        res.writeHead(307, { location: '/roster/v2/conference/participants' }).end();
        return;
      }
      if (req.url !== '/roster/v2/conference/participants') { res.writeHead(404).end(); return; }
      const devices = members.map((opaqueUserId, i) => ({ demuxId: 16 * (i + 1), opaqueUserId }));
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ conferenceId: 'current', participants: devices.slice(0, 2), pendingClients: devices.slice(2) }));
    });
    await new Promise((resolve, reject) => {
      site.once('error', reject);
      site.listen(0, '127.0.0.1', resolve);
    });
    site.unref();
    return { port: site.address().port };
  },
  async callLinkCiphertexts({ names }) {
    const link = CallLinkSecretParams.deriveFromRootKey(Buffer.alloc(16, 0x42));
    return names.map(name => b64(link.encryptUserId(libsignal.Aci.parseFromServiceIdString(account(name).device.aci)).serialize()));
  },
  async waitForOpaqueCall({ account: name, timeout = 15000 }) {
    const queue = outerTypes.get(name).call;
    const deadline = Date.now() + timeout;
    while (queue.length === 0) {
      if (Date.now() > deadline) throw new Error(`timed out waiting for opaque call message to ${name}`);
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    return queue.shift();
  },
  async waitForTyping({ account: name, timeout = 15000 }) {
    const queue = typingQueues.get(name);
    const deadline = Date.now() + timeout;
    while (queue.length === 0) {
      if (Date.now() > deadline) throw new Error(`timed out waiting for typing to ${name}`);
      await new Promise((r) => setTimeout(r, 20));
    }
    const t = queue.shift();
    return { ...t, action: t.action === Proto.TypingMessage.Action.STARTED ? 'started' : 'stopped' };
  },
  // A second device on a contact's account: the next send to them gets 409 (missing device).
  async addSecondaryDevice({ account: name }) {
    const device = await server.createSecondaryDevice(account(name));
    return { deviceId: device.deviceId };
  },
  // The contact re-installs: new identity and registration ids, same ACI → 410 (stale devices).
  // `openSession`: the new installation fetches our pre-keys, so it can write to us first.
  async reregister({ account: name, openSession = false }) {
    const old = account(name);
    const fresh = await server.reregisterPrimaryDevice({ aci: old.device.aci, profileName: old.profileName });
    accounts[name] = fresh;
    instrumentTyping(name, fresh);
    if (openSession) await fresh.addSingleUseKey(needDesktop(), await needDesktop().popSingleUseKey(ServiceIdKind.ACI), ServiceIdKind.ACI);
    return { aci: fresh.device.aci, identityKey: b64(fresh.publicKey.serialize()) };
  },
  async setStorageState() {
    let state = StorageState.getEmpty();
    state = state.updateAccount({
      profileKey: phone.profileKey.serialize(),
      givenName: 'Phone',
      familyName: 'Owner',
      readReceipts: true,
      typingIndicators: true,
      linkPreviews: false,
      universalExpireTimer: 3600,
      preferredReactionEmoji: ['👍', '🫖'],
      noteToSelfMarkedUnread: true,
    });
    state = state.addContact(alice, {
      identityState: Proto.ContactRecord.IdentityState.VERIFIED,
      identityKey: alice.publicKey.serialize(),
      whitelisted: true,
      profileKey: alice.profileKey.serialize(),
      givenName: 'Alice',
      familyName: 'Liddell',
      systemGivenName: 'Ally',
      markedUnread: true,
      note: 'met at the tea party',
    });
    const group = await phone.createGroup({ title: 'Tea party', members: [phone, alice] });
    state = state.addGroup(group, { whitelisted: true, archived: true, mutedUntilTimestamp: 4102444800000n });
    state = state.pin(alice);
    state = state.pinGroup(group);
    state = await phone.setStorageState(state);
    lastStorageState = state;
    return { version: Number(state.version), groupMasterKey: b64(group.masterKey), aliceIdentityKey: b64(alice.publicKey.serialize()) };
  },
  // A later change by the phone, announced with SyncMessage.FetchLatest(STORAGE_MANIFEST).
  async updateStorageState({ archiveAlice = true }) {
    const state = await phoneStorageWrite((st) => st.updateContact(alice, { archived: archiveAlice }));
    await phone.sendFetchStorage({ timestamp: Date.now() });
    return { version: Number(state.version) };
  },
  // Every non-conversation record type, an unknown item type, and AccountRecord fields this
  // client only passes through (payments, donor, backup tier).
  async setStorageRecords() {
    const state = await phoneStorageWrite((base) => {
    let state = base;
    const T = Proto.ManifestRecord.Identifier.Type;
    const now = Date.now();
    const uuid = (s) => Buffer.from(s.replace(/-/g, ''), 'hex');
    const aliceRecipient = { identifier: { contact: { serviceIdBinary: alice.device.aciBinary } } };
    state = state.updateAccount({
      payments: { enabled: true, entropy: Buffer.alloc(32, 7) },
      donorSubscriberId: Buffer.alloc(32, 9),
      donorSubscriberCurrencyCode: 'EUR',
      backupTier: 200n,
      notificationProfileManualOverride: { override: { disabledAtTimestampMs: BigInt(now - 1000) } },
      usernameLink: { entropy: Buffer.alloc(32, 3), serverId: Buffer.alloc(16, 4), color: Proto.AccountRecord.UsernameLink.Color.GREEN },
    });
    state = state.addRecord({ type: T.STORY_DISTRIBUTION_LIST, record: { storyDistributionList: {
      identifier: uuid('2f8d8d6e-7b55-4c3b-9c1e-1a2b3c4d5e6f'), name: 'Close friends', allowsReplies: true, isBlockList: false,
      recipientServiceIdsBinary: [alice.device.aciBinary], deletedAtTimestamp: 0n } } });
    state = state.addRecord({ type: T.STICKER_PACK, record: { installedStickerPack: {
      packId: Buffer.alloc(16, 0xaa), packKey: Buffer.alloc(32, 0xbb), position: 2 } } });
    state = state.addRecord({ type: T.STICKER_PACK, record: { installedStickerPack: {
      packId: Buffer.alloc(16, 0xcc), deletedAtTimestamp: BigInt(now - 60_000) } } });
    state = state.addRecord({ type: T.FAVORITE_STICKER_PACK, record: { sticker: {
      packId: Buffer.alloc(16, 0xaa), packKey: Buffer.alloc(32, 0xbb), stickerId: 3, favoritedAtTimestamp: BigInt(now - 5000) } } });
    state = state.addRecord({ type: T.CALL_LINK, record: { callLink: {
      rootKey: Buffer.alloc(16, 0x11), deletedAtTimestampMs: BigInt(now - 120_000) } } });
    state = state.addRecord({ type: T.CHAT_FOLDER, record: { chatFolder: {
      id: uuid('6a1c3a52-0c2e-4b8e-8f00-123456789abc'), name: 'Tea', position: 1, showOnlyUnread: false, showMutedChats: true,
      includeAllIndividualChats: false, includeAllGroupChats: true, folderType: Proto.ChatFolderRecord.FolderType.CUSTOM,
      includedRecipients: [aliceRecipient], excludedRecipients: [], deletedAtTimestampMs: 0n } } });
    state = state.addRecord({ type: T.NOTIFICATION_PROFILE, record: { notificationProfile: {
      id: Buffer.alloc(16, 0x5a), name: 'Work', emoji: '💼', color: 0xff00ff00, createdAtMs: BigInt(now - 86_400_000), allowAllCalls: true,
      allowAllMentions: false, allowedMembers: [aliceRecipient], scheduleEnabled: true, scheduleStartTime: 900, scheduleEndTime: 1730,
      scheduleDaysEnabled: [1, 2, 3, 4, 5], deletedAtTimestampMs: 0n } } });
    state = state.addRecord({ type: T.HIDDEN_STICKER_PACK, record: { hiddenStickerPack: {
      packId: Buffer.alloc(16, 0xdd), packKey: Buffer.alloc(32, 0xee) } } });
    return state;
    });
    return { version: Number(state.version) };
  },
  // The phone's view of storage once its version passes `after`: every record, bytes as base64.
  async storageRecords({ after = -1, timeout = 10000 }) {
    let state = await phone.getStorageState();
    if (!state || !(Number(state.version) > after)) {
      state = await phone.waitForStorageState({ after: state, predicate: (st) => Number(st.version) > after, timeout });
    }
    lastStorageState = state;
    const plain = (v) => JSON.parse(JSON.stringify(v, (_, x) => {
      if (typeof x === 'bigint') return Number(x);
      if (x && x.type === 'Buffer' && Array.isArray(x.data)) return Buffer.from(x.data).toString('base64');
      if (x instanceof Uint8Array) return Buffer.from(x).toString('base64');
      return x;
    }));
    const records = state.filterRecords(() => true).map((r) => ({ type: r.type, key: b64(r.key), record: plain(r.record) }));
    return { version: Number(state.version), records, orphaned: phone.getOrphanedStorageKeys().length };
  },
  // A phone-side change made while the desktop also changes something (409 path).
  async updateGroupRecord({ masterKey }) {
    const group = { masterKey: Buffer.from(masterKey, 'base64') };
    const state = await phoneStorageWrite(st => st.updateGroup(group, {
      blocked: false, whitelisted: true, archived: false, mutedUntilTimestamp: 0n,
    }));
    return { version: Number(state.version) };
  },
  async updateAliceRecord({ markedUnread = false, nickname = null }) {
    const state = await phoneStorageWrite((st) =>
      st.updateContact(alice, { markedUnread, ...(nickname ? { nickname: { given: nickname, family: '' } } : {}) }));
    return { version: Number(state.version) };
  },
  async sendSenderKey({ from }) {
    return { distributionId: await account(from).sendSenderKey(needDesktop()) };
  },
  async sendSyncSent({ text, timestamp, destination = 'alice' }) {
    const env = await phone.encryptSyncSent(needDesktop(), text, { timestamp, destinationServiceId: account(destination).device.aci });
    await server.send(needDesktop(), env);
    return {};
  },
  async sendReceipt({ from, type, timestamps, timestamp }) {
    if (type === 'viewed') {
      // PrimaryDevice.sendReceipt only knows Delivery and Read.
      const receiptMessage = { type: Proto.ReceiptMessage.Type.VIEWED, timestamp: timestamps.map((t) => BigInt(t)) };
      await account(from).sendRaw(needDesktop(), wrap({ receiptMessage }), { timestamp });
      return {};
    }
    const t = { delivery: ReceiptType.Delivery, read: ReceiptType.Read }[type];
    await account(from).sendReceipt(needDesktop(), { type: t, messageTimestamps: timestamps, timestamp });
    return {};
  },
  async sendTyping({ from, action, timestamp }) {
    const a = action === 'started' ? Proto.TypingMessage.Action.STARTED : Proto.TypingMessage.Action.STOPPED;
    await account(from).sendRaw(needDesktop(), wrap({ typingMessage: { timestamp: BigInt(timestamp), action: a, groupId: null } }), { timestamp });
    return {};
  },
  async sendEdit({ from, targetTimestamp, text, timestamp }) {
    await account(from).sendRaw(
      needDesktop(),
      wrap({ editMessage: { targetSentTimestamp: BigInt(targetTimestamp), dataMessage: dataMessage(text, timestamp) } }),
      { timestamp },
    );
    return {};
  },
  async sendDecryptionError({ from, timestamp, plaintext = false, originalDevice = 1 }) {
    const sender = account(from);
    const dem = DecryptionErrorMessage.forOriginal(Buffer.from([0]), CiphertextMessageType.SenderKey, timestamp, originalDevice);
    if (!plaintext) {
      await sender.sendRaw(needDesktop(), wrap({ decryptionErrorMessage: dem.serialize() }), { timestamp });
      return {};
    }
    // Real clients send decryption errors as PLAINTEXT_CONTENT envelopes.
    const envelope = Proto.Envelope.encode({
      type: Proto.Envelope.Type.PLAINTEXT_CONTENT,
      sourceServiceIdBinary: sender.device.aciBinary,
      sourceDeviceId: sender.device.deviceId,
      destinationServiceIdBinary: ServiceId.parseFromServiceIdString(needDesktop().aci).getServiceIdBinary(),
      updatedPniBinary: null,
      serverTimestamp: BigInt(timestamp),
      clientTimestamp: BigInt(timestamp),
      content: PlaintextContent.from(dem).serialize(),
      serverGuid: null, ephemeral: null, urgent: null, story: null, reportSpamToken: null, serverGuidBinary: null,
      sourceServiceId: null, destinationServiceId: null, updatedPni: null,
    });
    await server.send(needDesktop(), Buffer.from(envelope));
    return {};
  },
};

const mockRequire = createRequire(import.meta.resolve('@signalapp/mock-server'));
const { realpathSync } = await import('node:fs');
out({
  event: 'ready',
  port,
  mockServer: {
    version: mockRequire('../package.json').version,
    path: realpathSync(join(import.meta.dirname, 'node_modules/@signalapp/mock-server')),
    libsignal: mockRequire('@signalapp/libsignal-client/package.json').version,
  },
  certificateAuthority: certs.certificateAuthority,
  serverTrustRoots: certs.serverTrustRoots,
  serverPublicParams: certs.serverPublicParams,
  genericServerPublicParams: certs.genericServerPublicParams,
  backupServerPublicParams: certs.backupServerPublicParams,
  phone: { aci: phone.device.aci, pni: phone.device.pni ?? null, number: phone.device.number ?? null,
    mediaRootBackupKey: Buffer.from(phone.mediaRootBackupKey).toString('base64') },
  alice: { aci: alice.device.aci, number: alice.device.number ?? null },
});

const rl = createInterface({ input: process.stdin });
rl.on('line', async (line) => {
  let msg;
  try { msg = JSON.parse(line); } catch { return; }
  const fn = commands[msg.cmd];
  try {
    if (!fn) throw new Error(`unknown command ${msg.cmd}`);
    out({ id: msg.id, ok: true, result: await fn(msg) });
  } catch (error) {
    log('command failed', msg.cmd, error?.stack ?? error);
    out({ id: msg.id, ok: false, error: String(error?.message ?? error) });
  }
});
rl.on('close', async () => { await server.close(); process.exit(0); });
