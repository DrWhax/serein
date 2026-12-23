// Run Desktop's scheduler on fixed instants. Avoid treating a civil day
// as a fixed number of hours when computing local midnight.
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import vm from 'node:vm';

export function compareProfiles({ git, tag, commit, root, candidate }) {
  const source = git('show',commit+':ts/types/NotificationProfile.std.ts');
  function part(from,to) {
    const a = source.indexOf(from);
    const b = source.indexOf(to, a);
    assert(a >= 0 && b > a, 'review Desktop profile extraction');
    return source.slice(a,b).replaceAll('export function ','function ');
  }
  const code = part('export function shouldNotify(', 'export function findNextProfileEvent(')
    + part('function isProfileEnabledBySchedule(', 'function getProfileById(');
  const DAY = 86400000;
  const api = vm.runInNewContext(stripTypeScriptTypes(code) +
    '\n;({shouldNotify,areAnyProfilesEnabledBySchedule,getMidnight,getDayOfWeek,findNextScheduledEnable,findNextScheduledDisable})',
    { DAY,HOUR:3600000,MINUTE:60000,DayOfWeek:{MONDAY:1,SUNDAY:7},isNumber:n=>typeof n==='number' });
  const zones = ['UTC','America/New_York','Europe/Amsterdam','Australia/Lord_Howe','Asia/Kathmandu'];
  const times = ['2026-03-08','2026-11-01','2026-03-29','2026-10-25','2026-04-05','2026-10-04'];
  const profiles = [];
  const before = process.env.TZ;
  try {
    for (const [z,zone] of zones.entries()) {
      process.env.TZ = zone;
      for (const date of times) {
        const base = new Date(date+'T00:00:00').getTime();
        for (const [start,end] of [[130,315],[2200,600],[900,900],[800,1700]]) {
          const instant = x => base + Math.trunc(x/100)*3600000 + (x%100)*60000;
          const finish = instant(end)+(end > start ? 0 : DAY);
          const wake = [instant(start)-1,instant(start),finish+1,finish,finish-1,base+2*DAY,base+7200000,base];
          const enabled = api.getDayOfWeek(base);
          for (const [index,time] of wake.entries()) {
            const mask = (profiles.length*37 + index*2 + z) % 64;
            const profile = {
              id:'focus',scheduleEnabled:!(mask&1),scheduleStartTime:start,scheduleEndTime:end,
              scheduleDaysEnabled:{[enabled]:true},allowAllCalls:!!(mask&2),allowAllMentions:!!(mask&4),
              allowedMembers:new Set(mask&8 ? ['chat'] : [])
            };
            const activeProfile = api.areAnyProfilesEnabledBySchedule({ time,profiles:[profile] });
            const valid = api.shouldNotify({isCall:!!(mask&16),isMentionOrReply:!!(mask&32),
              conversationId:'chat',activeProfile});
            profiles.push([z,time,start,end,enabled,mask,api.getMidnight(time-DAY),api.getDayOfWeek(time-DAY),
              api.getMidnight(time),api.getDayOfWeek(time),Number(!!activeProfile),Number(valid),
              api.findNextScheduledEnable({profile,time}) ?? -1,api.findNextScheduledDisable({profile,time}) ?? -1]);
          }
        }
      }
    }
  } finally {
    if (before === undefined) delete process.env.TZ; else process.env.TZ=before;
  }
  const path=root+'Verification/System/desktop-profiles.json';
  const result=JSON.stringify({tag,commit,zones,profiles})+'\n';
  if (candidate || ['--write','--write-profiles'].includes(process.argv[2])) {
    writeFileSync(path,result,{flag:candidate?'wx':'w'});
  } else assert.equal(readFileSync(path,'utf8'),result,'Desktop profile fixture changed');
  console.log('Desktop profiles: 960 clock observations in 5 time zones');
}
