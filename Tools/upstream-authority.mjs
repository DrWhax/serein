// Load the same Desktop revision and conversation adapter as the other
// decision fixtures. Only external I/O and the timestamp units are supplied.
import { strict as assert } from 'node:assert';
import { readFileSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import vm from 'node:vm';

export async function authority({ source, extract, chat, env, tag, commit, root, now }) {
  const noop = () => {};
  env.window.reduxActions = { conversations: { onConversationClosed: noop } };
  Object.assign(env.itemStorage.user, { getCheckedAci: () => 'me', getOptionalPni: noop });
  const requests = [];
  for (let mask = 0; mask < 4; mask++) {
    for (let a = 1; a <= 6; a++) for (let b = 1; b <= 6; b++) {
      const c = chat({ blocked: !!(mask & 1), profileSharing: !!(mask & 2) });
      c.sendProfileKeyUpdate = noop;
      const row = [mask,a,b];
      // Initial delivery, local response, then a repeated linked delivery.
      for (const [response, origin] of [[a,'linked'], [b,'local'], [a,'linked']]) {
        await c.applyMessageRequestResponse(response, { source: origin, blockedAt: now }, { shouldSave: false });
        row.push(...[c.isBlocked(), !!c.get('profileSharing'), !!c.get('destroyed'),
                     !!c.get('isReported'), c.get('messageRequestResponseType')].map(Number));
      }
      requests.push(row);
    }
  }

  const importer = source('services/backups/import.preload.ts');
  const calc = extract(source('util/expirationTimer.std.ts'), 'export function calculateExpirationTimestamp(',
                       'export function getStoryExpirationStartTimestamp(').replace('export ', '');
  const expiry = extract(importer, '    const expirationTimestamp = calculateExpirationTimestamp({',
                         '    let attributes: MessageAttributesType').replaceAll('this.#now','now');
  const deleted = extract(importer, '    if (item.adminDeletedMessage) {', '    if (item.stickerMessage) {')
    .replaceAll('this.#recipientIdToConvo','recipients');
  const evaluate = vm.runInNewContext(stripTypeScriptTypes(calc +
    '\n(function(item, expirationStartTimestamp, expireTimer, now) {\n' +
    'const logId = "fixture";\n' + expiry + deleted +
    '\nreturn { message: { body: item.standardMessage.body } };\n})'), {
      isNumber: v => typeof v === 'number', DurationInSeconds: { toMillis: n => n*1000 },
      strictAssert: assert, recipients: new Map([[2,{serviceId:'admin'}]]), isAciString: v => v === 'admin',
    });
  const restores = [];
  for (const [kind,item] of [{standardMessage:{body:'past'}},{remoteDeletedMessage:{}},
                               {adminDeletedMessage:{adminId:2}}].entries()) {
    for (const clock of [2999,3000,3001]) {
      const message = evaluate(item,1000,2,clock)?.message;
      restores.push([kind,clock,!!message,!!message?.body,!!message?.isErased,
                     !!message?.deletedForEveryone,message?.deletedForEveryoneByAdminAci === 'admin'].map(Number));
    }
  }
  const path = root + 'Verification/System/desktop-authority.json';
  const output = JSON.stringify({tag,commit,requests,restores}) + '\n';
  if (process.argv[2] === '--candidate' || process.argv[2] === '--write') {
    writeFileSync(path,output,{flag:process.argv[2] === '--candidate' ? 'wx' : 'w'});
  } else assert.equal(output,readFileSync(path,'utf8'));
  console.log('Desktop authority requests=' + requests.length + ' restores=' + restores.length);
}
