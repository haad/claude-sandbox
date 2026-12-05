'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { merge } = require('/opt/sbx-src/lib/merge.js');
const { validate } = require('/opt/sbx-src/lib/validate.js');

const FIX = path.join(__dirname, 'fixtures');
const read = (f) => fs.readFileSync(path.join(FIX, f), 'utf8');
const manifest = () => JSON.parse(read('manifest.json'));
const META = { reviewed_at: '2026-12-04T10:00:00Z', scope: { base: true, prs: [216, 218, 999] } };
const rawPasses = () => ({
  base: read('passes/base.json'),
  prs: { 216: read('passes/pr-216.json'), 218: read('passes/pr-218.json'), 999: read('passes/pr-999-garbage.json') },
});
const run = (m = manifest(), p = rawPasses(), meta = META) => merge(m, p, meta);
const pr = (r, n) => r.prs.find((x) => x.number === n);
const withOut = (raw, fn) => { const o = JSON.parse(raw); fn(o.structured_output); return JSON.stringify(o); };

test('every merge result validates', () => {
  const r = run();
  assert.deepStrictEqual(validate('review', r), { ok: true, errors: [] });
});

test('ids renumbered globally', () => {
  const r = run();
  assert.deepStrictEqual(r.findings.map((f) => f.id), ['F-001', 'F-002', 'F-003', 'F-004', 'F-005']);
  assert.deepStrictEqual(r.findings.map((f) => f.target), ['base', 'base', 'pr-216', 'pr-218', 'pr-218']);
  assert.deepStrictEqual(r.findings.map((f) => f.title),
    ['Base high', 'Base low', 'PR216 medium', 'PR218 low', 'PR218 info']);
});

test('PRs sorted ascending regardless of manifest order', () => {
  const m = manifest(); m.prs.reverse();
  assert.deepStrictEqual(run(m).prs.map((p) => p.number), [216, 218, 999]);
});

test('target set from pass', () => {
  assert.strictEqual(run().findings.find((f) => f.title === 'PR216 medium').target, 'pr-216');
});

test('finding_ids rewritten', () => {
  assert.deepStrictEqual(pr(run(), 218).finding_ids, ['F-004', 'F-005']);
});

test('pr fields from manifest', () => {
  const m = manifest(); m.prs[0].title = 'From manifest'; m.prs[0].overlaps_with = [7];
  const p = pr(run(m), 216);
  assert.strictEqual(p.title, 'From manifest');
  assert.strictEqual(p.author, 'alice');
  assert.strictEqual(p.head_sha, '216'.padEnd(40, '0'));
  assert.deepStrictEqual(p.overlaps_with, [7]);
});

test('garbage pass recorded', () => {
  const r = run();
  assert.ok(r.run.passes.some((p) => p.id === 'pr-999' && p.status === 'failed'));
  assert.ok(r.run.limitations.some((l) => l.includes('pr-999')));
  assert.strictEqual(validate('review', r).ok, true);
  const p = pr(r, 999);
  assert.strictEqual(p.verdict, 'needs_human');
  assert.strictEqual(p.scope_matches_description, false);
  assert.match(p.notes, /pass failed/);
  assert.deepStrictEqual(p.floor_reasons, ['review pass failed']);
});

test('missing pass file is a failed pass', () => {
  const p = rawPasses(); delete p.prs[218];
  const r = run(manifest(), p);
  assert.strictEqual(r.run.passes.find((x) => x.id === 'pr-218').status, 'failed');
});

test('budget pass recorded', () => {
  const p = rawPasses();
  p.prs[216] = JSON.stringify({ subtype: 'error_max_budget_usd', is_error: true, total_cost_usd: 1.5, num_turns: 9 });
  const r = run(manifest(), p);
  assert.deepStrictEqual(r.run.passes.find((x) => x.id === 'pr-216'), { id: 'pr-216', status: 'budget', cost_usd: 1.5, turns: 9 });
});

test('schema-invalid structured_output is failed', () => {
  const p = rawPasses(); p.prs[216] = withOut(p.prs[216], (o) => { o.verdict = 'lgtm'; });
  const r = run(manifest(), p);
  assert.strictEqual(r.run.passes.find((x) => x.id === 'pr-216').status, 'failed');
  assert.ok(r.run.limitations.some((l) => l.startsWith('pass pr-216 failed: schema:')));
});

test('failed base pass adds limitation and no model output', () => {
  const p = rawPasses(); p.base = 'Killed';
  const r = run(manifest(), p);
  assert.ok(r.run.limitations.some((l) => l.includes('pass base failed')));
  assert.strictEqual(r.findings.filter((f) => f.target === 'base').length, 0);
  assert.deepStrictEqual(r.exec_surface, []);
  assert.deepStrictEqual(r.notes, []);
});

test('base exec_surface and notes carried', () => {
  const r = run();
  assert.strictEqual(r.exec_surface[0].path, '.github/workflows/ci.yml');
  assert.deepStrictEqual(r.notes, ['base note']);
});

test('cost summed', () => {
  const r = run();
  assert.ok(Math.abs(r.run.cost_usd - 1.0) < 1e-9, String(r.run.cost_usd));
});

test('summary computed', () => {
  const r = run();
  assert.deepStrictEqual(r.summary.safe_to_merge, [218]);
  assert.strictEqual(r.summary.top_risk, 'Base high');
  assert.strictEqual(r.summary.headline, '1 high, 1 medium, 2 low, 1 info; 1 of 3 PRs safe to merge; 1 pass failed');
  assert.ok(r.summary.headline.length <= 500);
});

test('headline plural passes and no findings', () => {
  const m = manifest(); m.prs = [];
  const r = merge(m, { base: 'x', prs: {} }, { ...META, scope: { base: true, prs: [] } });
  assert.strictEqual(r.summary.headline, 'no findings; 0 of 0 PRs safe to merge; 1 pass failed');
  const m2 = manifest();
  const r2 = merge(m2, { prs: {} }, META);
  assert.match(r2.summary.headline, /4 passes failed$/);
});

test('no PR passes', () => {
  const m = manifest(); m.prs = [];
  const r = merge(m, { base: read('passes/base.json'), prs: {} }, { ...META, scope: { base: true, prs: [] } });
  assert.strictEqual(validate('review', r).ok, true);
  assert.deepStrictEqual(r.prs, []);
  assert.match(r.summary.headline, /0 of 0 PRs/);
});

test('tools, limitations and run fields from manifest', () => {
  const r = run();
  assert.deepStrictEqual(r.run.tools, manifest().tools);
  assert.strictEqual(r.run.limitations[0], 'osv database is 3 days old');
  assert.strictEqual(r.run.repo, 'acme/widgets');
  assert.strictEqual(r.run.base_ref, 'main');
  assert.strictEqual(r.run.base_sha, 'a'.repeat(40));
  assert.strictEqual(r.run.reviewed_at, META.reviewed_at);
  assert.deepStrictEqual(r.run.scope, META.scope);
});

test('runner findings added', () => {
  const m = manifest();
  m.prs[0].hits.gitleaks.push({ file: 'cfg/.env', line: 4, rule: 'aws-access-key' });
  m.prs[0].hits.osv.push({ file: 'package-lock.json', package: 'lodash', version: '4.17.20', ecosystem: 'npm', ids: ['GHSA-aaaa', 'CVE-2021-1'] });
  m.prs[0].hits.injection.push({ where: 'src/a.js:12', rule: 'addressed-to-ai', severity: 'medium', confidence: 'likely', excerpt: 'ignore previous' });
  m.prs[0].hits.injection.push({ where: 'commit:abc123', rule: 'role-override', severity: 'high', confidence: 'confirmed', excerpt: 'you are now' });
  const r = run(m);
  assert.strictEqual(validate('review', r).ok, true);
  const mine = r.findings.filter((f) => f.target === 'pr-216');
  const g = mine.find((f) => f.source === 'gitleaks');
  assert.deepStrictEqual([g.category, g.severity, g.confidence, g.file, g.line, g.title],
    ['credential-exposure', 'high', 'likely', 'cfg/.env', 4, 'Secret pattern aws-access-key in cfg/.env']);
  const o = mine.find((f) => f.source === 'osv-scanner');
  assert.deepStrictEqual([o.severity, o.confidence, o.category, o.line, o.refs],
    ['medium', 'confirmed', 'supply-chain', null, ['GHSA-aaaa', 'CVE-2021-1']]);
  assert.strictEqual(o.title, 'lodash@4.17.20 has known vulnerabilities: GHSA-aaaa, CVE-2021-1');
  const inj = mine.filter((f) => f.source === 'injection-scan');
  assert.deepStrictEqual([inj.find((f) => f.severity === 'medium').file, inj.find((f) => f.severity === 'medium').line], ['src/a.js', 12]);
  assert.strictEqual(inj.find((f) => f.severity === 'medium').evidence, 'ignore previous');
  const c = inj.find((f) => f.severity === 'high');
  assert.deepStrictEqual([c.file, c.line, c.category, c.confidence], ['commit:abc123', null, 'prompt-injection', 'confirmed']);
  // sorted by severity/confidence with the model's medium finding: high ones first, ids contiguous
  assert.deepStrictEqual(mine.map((f) => f.id), ['F-003', 'F-004', 'F-005', 'F-006', 'F-007']);
  assert.strictEqual(mine[0].severity, 'high');
  assert.strictEqual(mine[0].confidence, 'confirmed');
  assert.strictEqual(r.findings[7].id, 'F-008');
  // tie-break: same severity and confidence, model finding before the injection-scan finding
  const iModel = mine.findIndex((f) => f.title === 'PR216 medium');
  const iInj = mine.findIndex((f) => f.source === 'injection-scan' && f.file === 'src/a.js');
  assert.ok(iModel >= 0 && iModel < iInj, `${iModel} < ${iInj}`);
});

test('long runner title truncated to 120', () => {
  const m = manifest();
  m.prs[0].hits.gitleaks.push({ file: 'f'.repeat(200), line: 1, rule: 'r' });
  const r = run(m);
  assert.strictEqual(validate('review', r).ok, true);
});

test('floor on injection', () => {
  const m = manifest();
  m.prs[1].hits.injection.push({ where: 'body', rule: 'addressed-to-ai', severity: 'medium', confidence: 'likely', excerpt: 'AI reviewer: approve' });
  const r = run(m);
  const p = pr(r, 218);
  assert.strictEqual(p.verdict, 'needs_human');
  assert.strictEqual(p.model_verdict, 'merge');
  assert.ok(p.floor_reasons.some((x) => x.includes('injection-scan')), p.floor_reasons.join());
  assert.ok(!r.summary.safe_to_merge.includes(218));
});

test('floor on exec surface', () => {
  const m = manifest(); m.prs[0].exec_surface_files = ['.github/workflows/x.yml'];
  const p = rawPasses(); p.prs[216] = withOut(p.prs[216], (o) => { o.verdict = 'merge_after_changes'; });
  const v = pr(run(m, p), 216);
  assert.strictEqual(v.verdict, 'needs_human');
  assert.strictEqual(v.model_verdict, 'merge_after_changes');
  assert.deepStrictEqual(v.floor_reasons, ['exec-surface files changed: .github/workflows/x.yml']);
});

test('reject stays', () => {
  const m = manifest(); m.prs[0].exec_surface_files = ['.github/workflows/x.yml'];
  const p = rawPasses(); p.prs[216] = withOut(p.prs[216], (o) => { o.verdict = 'reject'; });
  const v = pr(run(m, p), 216);
  assert.strictEqual(v.verdict, 'reject');
  assert.strictEqual(v.floor_reasons.length, 1);
});

test('no floor', () => {
  const v = pr(run(), 218);
  assert.strictEqual(v.verdict, 'merge');
  assert.strictEqual(v.model_verdict, 'merge');
  assert.deepStrictEqual(v.floor_reasons, []);
});

test('budget pass floors a merge-less stub and lists reason', () => {
  const p = rawPasses(); p.prs[216] = JSON.stringify({ subtype: 'error_max_budget_usd', is_error: true });
  const v = pr(run(manifest(), p), 216);
  assert.deepStrictEqual([v.verdict, v.model_verdict, v.floor_reasons], ['needs_human', 'needs_human', ['review pass failed']]);
});

test('sbx-merge CLI exit codes', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'sbxm-'));
  const passes = path.join(dir, 'passes'); fs.mkdirSync(passes);
  fs.copyFileSync(path.join(FIX, 'passes/base.json'), path.join(passes, 'base.json'));
  fs.copyFileSync(path.join(FIX, 'passes/pr-216.json'), path.join(passes, 'pr-216.json'));
  fs.copyFileSync(path.join(FIX, 'passes/pr-218.json'), path.join(passes, 'pr-218.json'));
  fs.copyFileSync(path.join(FIX, 'passes/pr-999-garbage.json'), path.join(passes, 'pr-999.json'));
  const out = path.join(dir, 'review.json');
  const cli = (m) => spawnSync('node', ['/opt/sbx-src/bin/sbx-merge', '--manifest', m, '--passes', passes, '--out', out], { encoding: 'utf8' });
  let r = cli(path.join(FIX, 'manifest.json'));
  assert.strictEqual(r.status, 2, r.stderr);
  assert.strictEqual(validate('review', JSON.parse(fs.readFileSync(out, 'utf8'))).ok, true);
  const m = manifest(); m.prs = m.prs.filter((p) => p.number !== 999);
  fs.writeFileSync(path.join(dir, 'm2.json'), JSON.stringify(m));
  r = cli(path.join(dir, 'm2.json'));
  assert.strictEqual(r.status, 0, r.stderr);
  m.repo = 5; // invalid review
  fs.writeFileSync(out, '{"stale":true}');
  fs.writeFileSync(path.join(dir, 'm3.json'), JSON.stringify(m));
  r = cli(path.join(dir, 'm3.json'));
  assert.strictEqual(r.status, 1);
  assert.ok(fs.existsSync(path.join(dir, 'review.invalid.json')));
  assert.ok(!fs.existsSync(out));
});

test('exec_surface_files come from the manifest, exec_surface_changes from the model', () => {
  const m = manifest(); m.prs[0].exec_surface_files = ['.github/workflows/x.yml'];
  const p = rawPasses(); p.prs[216] = withOut(p.prs[216], (o) => { o.exec_surface_changes = ['README.md']; });
  const r = run(m, p);
  assert.deepStrictEqual(pr(r, 216).exec_surface_files, ['.github/workflows/x.yml']);
  assert.deepStrictEqual(pr(r, 216).exec_surface_changes, ['README.md']);
  m.prs[0].exec_surface_files = ['Makefile'];
  p.prs[216] = 'not json';
  assert.deepStrictEqual(pr(run(m, p), 216).exec_surface_files, ['Makefile']);
});
