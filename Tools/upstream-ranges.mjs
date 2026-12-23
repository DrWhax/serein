// Use the pinned Desktop renderer and its protobuf style values. The fixture
// records UTF-16 positions, rebased mentions and spoiler grouping, not pixels.
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import vm from 'node:vm';

export function compareRanges({git, tag, commit, root, candidate}) {
  const source = git('show', commit + ':ts/types/BodyRange.std.ts');
  const proto = git('show', commit + ':protos/SignalService.proto');
  const styles = proto.match(/message BodyRange\s*\{\s*enum Style\s*\{([^}]+)\}/)?.[1];
  assert(styles, 'missing BodyRange style');
  const Style = Object.fromEntries(Array.from(styles.matchAll(/([A-Z]+)\s*=\s*(\d+)/g), m => [m[1], Number(m[2])]));
  const start = source.indexOf('const STYLE_FLAG:');
  const end = source.indexOf('const TRUNCATION_CHAR', start);
  const helpers = source.indexOf('  export function isMention<T');
  const stop = source.indexOf('  export function overlaps(', helpers);
  assert(start > 0 && end > start && helpers > 0 && stop > helpers, 'BodyRange extraction changed');
  const code = (source.slice(helpers, stop) +
    '\nconst BodyRange = {Style,isMention,isFormatting,isLink,isDisplayOnly};\n' +
    source.slice(start, end)).replace(/export function /g, 'function ');
  const compiled = stripTypeScriptTypes(code);
  const api = vm.runInNewContext(compiled + '\n;({collapseRangesToDisplayNodes,groupContiguousSpoilers})',
    { Style, strictAssert:assert, isNumber:x => typeof x === 'number' });
  const text = "A🌍e\u0301\uFFFC🇳🇱Z";
  assert.equal(text.length, 11);
  const ranges = [
    {start:0,length:6,style:1}, {start:1,length:9,style:2},
    {start:3,length:8,style:1}, {start:1,length:9,style:3,spoilerId:7},
    {start:5,length:1,mentionAci:'peer',conversationID:'chat',replacementText:'Ada'},
    {start:5,length:6,style:4}, {start:0,length:5,style:5},
    {start:10,length:1,style:3,spoilerId:7}
  ];
  const richText = Array.from({length:256}, (_,mask) => {
    const nodes = api.collapseRangesToDisplayNodes(text, ranges.filter((_,i)=>mask & (1<<i)));
    assert.equal(nodes.map(n=>n.text).join(''), text);
    const flags = nodes.flatMap(n=>Array.from({length:n.length}, (_,i) =>
      Number(n.isBold) + 2*Number(n.isItalic) + 4*Number(!!n.isSpoiler) +
      8*Number(n.isStrikethrough) + 16*Number(n.isMonospace) +
      32*Number(n.mentions.some(m=>m.start === i && m.mentionAci === 'peer' && m.replacementText === 'Ada'))));
    const grouped = api.groupContiguousSpoilers(nodes);
    return [flags.join(','),nodes.map(n=>n.start).join(','),
      grouped.map(n=>n.spoilerChildren?.length ?? 0).join(',')].join('/');
  });
  const path = root+'Verification/System/desktop-ranges.json';
  const result = JSON.stringify({tag,commit,richText})+'\n';
  if (candidate || ['--write','--write-ranges'].includes(process.argv[2])) {
    writeFileSync(path,result,{flag:candidate?'wx':'w'});
  } else assert.equal(result, readFileSync(path,'utf8'), 'Desktop range fixture changed');
  console.log('Desktop rich text: 256 UTF-16 histories');
}
