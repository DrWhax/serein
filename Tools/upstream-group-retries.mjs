// Execute the pinned modifyGroupV2 loop through the PATCH boundary.
// A no-change builder ends a schedule without invoking delivery side effects.
import { writeFileSync } from 'node:fs';
import assert from 'node:assert/strict';
import { stripTypeScriptTypes } from 'node:module';
import vm from 'node:vm';

export async function compareGroupRetries(git, commit, output) {
  const text = git('show', commit + ':ts/groups.preload.ts');
  const start = text.indexOf('export async function modifyGroupV2(');
  const end = text.indexOf('\n}\n', start);
  assert(start >= 0 && end > start);
  const src = stripTypeScriptTypes(text.slice(start + 7, end + 2));
  let trace, now, mask, fail;
  const member = {
    idForLogging: () => 'fixture',
    set(values) {
      assert.equal(values.profileKeyCredential, null);
      assert.equal(values.profileKeyCredentialExpiration, null);
      trace += 'C';
    },
  };
  const modify = vm.runInNewContext(src + '\nmodifyGroupV2', {
    MINUTE: 60_000, Date: { now: () => now }, getIsGroupV2: () => true,
    log: { info() {}, warn() {}, error() {} }, strictAssert: assert,
    Errors: { toLogFormat: String }, window: { waitForEmptyEventQueue() {} },
    profileService: { getProfileKeyCredential() {} },
    uploadGroupChange() { throw fail; },
  });
  const conversation = {
    idForLogging: () => 'fixture', attributes: {groupId: 'g', secretParams: 's', publicParams: 'p'},
    get: key => key === 'revision' ? 1 : undefined,
    queueJob: (_, job) => job(),
    fetchLatestGroupV2Data(options) {
      assert.equal(options.force, true);
      trace += 'R';
    },
  };
  const rows = [];
  for (let n = 0; n < 3125; n++) {
    mask = n;
    now = 71;
    trace = '';
    fail = undefined;
    try {
      await modify({ conversation, name: 'test', usingCredentialsFrom: [member],
        createGroupChange() {
          const event = mask % 5;
          mask = Math.floor(mask / 5);
          if (event === 4) { trace += 'N'; return; }
          now = event === 1 ? 60072 : 60071;
          fail = Object.assign(new Error('fixture'), {code: [409,409,400,403][event]});
          return { version: 2 };
        },
      });
    } catch (error) {
      assert.equal(error, fail);
      if (error.code === 409) {
        assert(trace.endsWith('R'));
        trace = trace.slice(0, -1) + 'X';
      } else {
        trace += 'F';
      }
    }
    rows.push(trace);
  }
  writeFileSync(output, rows.join('\n') + '\n');
}
