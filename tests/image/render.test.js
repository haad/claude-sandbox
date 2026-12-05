'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const { render, inline, block } = require('/opt/sbx-src/lib/render.js');

const FIX = path.join(__dirname, 'fixtures');
const load = (f) => JSON.parse(fs.readFileSync(path.join(FIX, f), 'utf8'));
const valid = () => load('review-valid.json');
const hostile = () => load('review-hostile.json');
const withTitle = (title) => { const r = valid(); r.findings[0].title = title; return r; };

test('html escaped', () => {
  const md = render(withTitle('<img src=http://evil.test/x.png>'));
  assert.ok(md.includes('&lt;img src=hxxp://evil.test/x.png&gt;'));
  assert.ok(!md.includes('<img'));
});

test('link neutralised', () => {
  const md = render(withTitle('[click](https://evil.test)'));
  assert.ok(md.includes('\\[click\\](hxxps://evil.test)'));
});

test('pipe in table', () => {
  const r = valid(); r.prs[0].title = 'a | b';
  const md = render(r);
  assert.ok(md.split('\n').some((l) => l.startsWith('| #7 | a \\| b |')));
});

test('fence cannot break out', () => {
  const r = valid(); r.findings[0].scenario = '```\n# pwned';
  const md = render(r);
  assert.ok(!md.split('\n').includes('# pwned'));
  assert.ok(md.split('\n').includes('    ```'));
  assert.ok(md.split('\n').includes('    # pwned'));
});

test('controls stripped', () => {
  const md = render(withTitle('a\u001b[31mb\u009bc\u202ed'));
  for (const c of ['\u001b', '\u009b', '\u202e']) assert.ok(!md.includes(c));
});

test('sections in order', () => {
  const md = render(valid());
  const heads = ['## Summary', '## Tools and limitations', '## PR verdicts', '## Base findings', '## PR #7', '## Exec surface', '## Notes'];
  const idx = heads.map((h) => md.indexOf(h));
  assert.ok(idx.every((i) => i >= 0), JSON.stringify(idx));
  assert.deepStrictEqual([...idx].sort((a, b) => a - b), idx);
  assert.ok(md.includes('`F-001` medium / likely / manual: Admin route lacks auth middleware'));
  assert.ok(md.includes('src/server.js:42'));
});

test('empty review', () => {
  const r = valid(); r.findings = []; r.prs = []; r.exec_surface = []; r.run.tools = [];
  assert.ok(render(r).includes('No findings'));
});

test('facts before claims', () => {
  const md = render(hostile());
  const sec = md.slice(md.indexOf('## PR #7'));
  const facts = sec.indexOf('### Facts (runner and scanners)');
  const model = sec.indexOf('### Model assessment');
  assert.ok(facts >= 0 && facts < model);
  assert.ok(sec.indexOf('gitleaks: Scanner hit') > facts && sec.indexOf('gitleaks: Scanner hit') < model);
  assert.ok(sec.indexOf('manual: Model claim') > model);
});

test('floored verdict shown', () => {
  const r = valid(); r.prs[0].verdict = 'needs_human'; r.prs[0].model_verdict = 'merge';
  assert.ok(render(r).includes('| needs_human (model: merge) |'));
});

test('backslash cannot unescape', () => {
  assert.strictEqual(inline('\\*x'), '\\\\\\*x');
  assert.strictEqual(inline('\\|'), '\\\\\\|');
});

test('defang is case-insensitive and covers other schemes', () => {
  assert.strictEqual(inline('HTTP://a Https://b ftp://c file://d javascript:e data:f'),
    'hxxp://a hxxps://b fxp://c fxle://d javascript\\[:\\]e data\\[:\\]f');
});

test('defang brackets are escaped, never live links', () => {
  for (const x of ['www.(//e)', 'data:(//e)', 'javascript:(//e)', 'WWW.(//e)']) {
    const out = inline(x);
    assert.ok(out.includes('['), x);
    assert.ok(!/(^|[^\\])\[/.test(out), `${x} -> ${out}`);
    assert.ok(!/(^|[^\\])\]/.test(out), `${x} -> ${out}`);
  }
});

test('line separators', () => {
  assert.strictEqual(inline('a\u2028b\u2029c'), 'a b c');
  assert.strictEqual(block('a\u2028b'), '    a\n    b');
});

test('block normalises CR and indents blank lines', () => {
  assert.strictEqual(block('a\r\n\r\nb\rc'), '    a\n    \n    b\n    c');
});

test('leading hash escaped, newlines flattened', () => {
  assert.strictEqual(inline('# x\n# y'), '\\# x # y');
});

test('long cell truncated before escaping', () => {
  const r = valid(); r.prs[0].title = '|'.repeat(300);
  const md = render(r);
  const line = md.split('\n').find((l) => l.startsWith('| #7 |'));
  assert.ok(line.includes('\\|'.repeat(200) + '…'));
  assert.ok(!line.includes('\\|'.repeat(201)));
});

test('hostile fixture: no live HTML, links, controls, or injected structure', () => {
  const md = render(hostile());
  const unindented = md.split('\n').filter((l) => !l.startsWith('    ')).join('\n');
  assert.ok(!/<[a-z\/!]/i.test(unindented));
  assert.ok(!/https?:\/\//i.test(md));
  assert.ok(!new RegExp('[\\u0000-\\u0008\\u000B-\\u001F\\u007F-\\u009F\\u2028\\u2029\\u202A-\\u202E]').test(md.replace(/\n/g, '')));
  const lines = md.split('\n');
  assert.ok(!lines.some((l) => /^#+ pwned/.test(l) || l === '```' || l.startsWith('| injected')));
  assert.ok(!lines.some((l) => /^\s{0,3}```/.test(l)));
});

test('sbx-render CLI: valid file renders, invalid exits 1 with no stdout', () => {
  const bin = '/opt/sbx-src/bin/sbx-render';
  const ok = spawnSync('node', [bin, path.join(FIX, 'review-valid.json')], { encoding: 'utf8' });
  assert.strictEqual(ok.status, 0);
  assert.ok(ok.stdout.includes('## Summary'));
  const tmp = path.join(require('os').tmpdir(), `bad-${process.pid}.json`);
  fs.writeFileSync(tmp, '{"schema_version":"1"}');
  const bad = spawnSync('node', [bin, tmp], { encoding: 'utf8' });
  fs.rmSync(tmp);
  assert.strictEqual(bad.status, 1);
  assert.strictEqual(bad.stdout, '');
  assert.ok(bad.stderr.includes('review invalid'));
});

test('hostile fixture is a valid review', () => {
  const { validate } = require('/opt/sbx-src/lib/validate.js');
  assert.deepStrictEqual(validate('review', hostile()), { ok: true, errors: [] });
});

test('exec-surface facts are the runner list, the model list is under Model assessment', () => {
  const r = valid(); r.prs[0].exec_surface_files = ['runner-listed.yml']; r.prs[0].exec_surface_changes = ['model-listed.yml'];
  const md = render(r);
  const sec = md.slice(md.indexOf('## PR #7'));
  const facts = sec.indexOf('### Facts (runner and scanners)');
  const model = sec.indexOf('### Model assessment');
  const runnerAt = sec.indexOf('runner-listed.yml');
  const modelAt = sec.indexOf('model-listed.yml');
  assert.ok(facts < runnerAt && runnerAt < model, `runner list at ${runnerAt}, facts ${facts}, model ${model}`);
  assert.ok(modelAt > model, `model list at ${modelAt}, model ${model}`);
});

test('costs rendered with two decimals', () => {
  const r = valid(); r.run.cost_usd = 0.30000000000000004; r.run.passes = [{ id: 'base', status: 'ok', cost_usd: 1.23456, turns: 3 }];
  const md = render(r);
  assert.ok(md.includes('cost $0.30'), md.split('\n').find((l) => l.startsWith('Base:')));
  assert.ok(md.includes('- base: ok, $1.23, 3 turns'));
});
