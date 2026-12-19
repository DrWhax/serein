// Signal-Desktop's own modules, loaded unmodified (through hooks.mjs), and the helpers the
// vector generator and the reverse check share.

import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { transform } from 'esbuild';

export const desktop = new URL('../../Signal-Desktop/', import.meta.url);
export const up = path => import(new URL(path, desktop).href);

const { Environment, setEnvironment } = await up('ts/environment.std.ts');
setEnvironment(Environment.Test, false); // permits upstream's test-only fixed IVs

export const C = await up('ts/Crypto.node.ts');
export const A = await up('ts/AttachmentCrypto.node.ts');
export const { CipherType } = await up('ts/types/Crypto.std.ts');
export const { logPadSize } = await up('ts/util/logPadSize.std.ts');
export const { getAesCbcCiphertextSize, getAttachmentCiphertextSize } = await up('ts/util/AttachmentCrypto.std.ts');
export const { MediaTier } = await up('ts/types/AttachmentDownload.std.ts');
export const { default: ProvisioningCipher } = await up('ts/textsecure/ProvisioningCipher.node.ts');
export const { SignalService: Proto } = await up('ts/protobuf/index.std.ts');

// Functions that live in modules too entangled to import (Electron, the whole message
// pipeline): the upstream source text itself is cut out, transpiled and evaluated.
export async function extract(path, start, end, name, rewrite = text => text) {
  const source = readFileSync(new URL(path, desktop), 'utf8');
  const from = source.indexOf(start);
  const to = source.indexOf(end, from);
  if (from < 0 || to < 0) throw new Error(`extract: markers not found in ${path}`);
  const { code } = await transform(rewrite(source.slice(from, to)), { loader: 'ts' });
  return new Function(`${code}\nreturn ${name};`)();
}
export const padMessage = await extract('ts/textsecure/OutgoingMessage.preload.ts', 'const PADDING_BLOCK', 'export default class', 'padMessage',
  text => text.replace('export function', 'function'));
// A private method: `#unpad(…) {…}` becomes `function unpad(…) {…}`.
export const unpad = await extract('ts/textsecure/MessageReceiver.preload.ts', '#unpad(paddedPlaintext', 'async #decryptSealedSender', 'unpad',
  text => `function ${text.slice(1)}`);

// MARK: helpers

export const hex = bytes => Buffer.from(bytes).toString('hex');
export const utf8 = s => new Uint8Array(Buffer.from(s, 'utf8'));
export const cat = (...parts) => new Uint8Array(Buffer.concat(parts.map(p => Buffer.from(p))));
/** Deterministic test bytes: SHA-256(label ‖ counter) stream. */
export function det(label, length) {
  const out = Buffer.alloc(length);
  for (let i = 0, block = 0; i < length; block += 1) {
    const h = createHash('sha256').update(`${label}:${block}`).digest();
    i += h.copy(out, i, 0, Math.min(32, length - i));
  }
  return new Uint8Array(out);
}
/** The plaintext pattern UpstreamVectorTests regenerates for large attachments. */
export function pattern(size) {
  const out = new Uint8Array(size);
  for (let i = 0; i < size; i += 1) out[i] = (i * 131 + (i >>> 8) * 17 + 89) & 0xff;
  return out;
}
/** Runs the oracle and records whether it accepted. */
export function verdict(fn) {
  try {
    return { ok: true, ...fn() };
  } catch (error) {
    // A function upstream removed or renamed is not upstream refusing the input.
    if (/is not a function|is not defined|Cannot read properties of/.test(error.message)) throw error;
    return { ok: false, error: String(error.message).slice(0, 80) };
  }
}
/** A clamped X25519 scalar (upstream warns about unclamped private keys). */
export function scalar(label) {
  const k = det(label, 32);
  k[0] &= 248; k[31] &= 127; k[31] |= 64;
  return k;
}
export function flip(bytes, index) {
  const out = new Uint8Array(bytes);
  out[(index + out.length) % out.length] ^= 0x01;
  return out;
}

/** The bytes of a hex string. */
export const unhex = text => new Uint8Array(Buffer.from(text, 'hex'));

/**
 * The provisioning envelope composed from Desktop's primitives. Since 8.39 ProvisioningCipher
 * does this in libsignal, with a key pair that cannot be pinned: generate.mjs asks it about the
 * same cases under its own key, and checks this reference against it both ways.
 * `change` alters the body, given what is signed and a function that signs anything.
 */
export function sealProvisioning(sender, recipientPublicKey, message, iv, change = ({ body }) => body) {
  const [aesKey, macKey] = provisioningKeys(sender, recipientPublicKey);
  const signed = cat([1], iv, C.encrypt(CipherType.AES256CBC, { key: aesKey, iv, plaintext: message }));
  const sign = b => cat(b, C.hmacSha256(macKey, b));
  return encodeEnvelope(sender.getPublicKey().serialize(), change({ body: sign(signed), signed, sign }));
}
/** The message in an envelope to `recipient`, or an error. */
export function openProvisioning(PublicKey, recipient, envelope) {
  const [publicKey, body] = decodeEnvelope(envelope);
  const [aesKey, macKey] = provisioningKeys(recipient, PublicKey.deserialize(Buffer.from(publicKey)));
  const signed = body.subarray(0, body.length - 32);
  if (body[0] !== 1 || hex(C.hmacSha256(macKey, signed)) !== hex(body.subarray(body.length - 32))) throw new Error('provisioning envelope: bad version or MAC');
  return C.decrypt(CipherType.AES256CBC, { key: aesKey, iv: signed.subarray(1, 17), ciphertext: signed.subarray(17) });
}
// ProvisionEnvelope { bytes publicKey = 1; bytes body = 2; }: only libsignal has the message now.
function encodeEnvelope(...fields) {
  const varint = n => (n < 128 ? [n] : [(n & 127) | 128, ...varint(n >>> 7)]);
  return cat(...fields.map((bytes, i) => cat([((i + 1) << 3) | 2, ...varint(bytes.byteLength)], bytes)));
}
function decodeEnvelope(envelope) {
  const fields = [];
  for (let at = 0; at < envelope.length;) {
    if (envelope[at++] !== (((fields.length + 1) << 3) | 2)) throw new Error('provisioning envelope: unexpected field');
    let length = 0;
    for (let shift = 0; ; shift += 7) { const b = envelope[at++]; length |= (b & 127) << shift; if (b < 128) break; }
    fields.push(envelope.subarray(at, at += length));
  }
  if (fields.length !== 2) throw new Error('provisioning envelope: missing field');
  return fields;
}
function provisioningKeys(privateKey, publicKey) {
  return C.deriveSecrets(new Uint8Array(privateKey.agree(publicKey)), new Uint8Array(32), utf8('TextSecure Provisioning Message'));
}
