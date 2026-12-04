'use strict';
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { validate } = require('/opt/sbx-src/lib/validate.js');

const load = () => JSON.parse(fs.readFileSync(path.join(__dirname, 'fixtures', 'review-valid.json'), 'utf8'));

test('valid review passes', () => {
  const r = validate('review', load());
  assert.deepStrictEqual(r, { ok: true, errors: [] });
});

test('unknown severity fails', () => {
  const d = load(); d.findings[0].severity = 'severe';
  const r = validate('review', d);
  assert.strictEqual(r.ok, false);
  assert.ok(r.errors.some((e) => e.includes('severity')), r.errors.join('\n'));
});

test('extra field fails', () => {
  const d = load(); d.findings[0].foo = 1;
  assert.strictEqual(validate('review', d).ok, false);
});

test('empty scenario fails', () => {
  const d = load(); d.findings[0].scenario = '';
  assert.strictEqual(validate('review', d).ok, false);
});

test('title over 120 chars fails', () => {
  const d = load(); d.findings[0].title = 'x'.repeat(121);
  assert.strictEqual(validate('review', d).ok, false);
});

test('headline over 500 chars fails', () => {
  const d = load(); d.summary.headline = 'x'.repeat(501);
  assert.strictEqual(validate('review', d).ok, false);
});

test('pr-pass without verdict fails', () => {
  const r = validate('pr-pass', {
    scope_matches_description: true, out_of_scope_files: [], exec_surface_changes: [],
    required_changes: [], notes: '', findings: [], limitations: [],
  });
  assert.strictEqual(r.ok, false);
});

test('pass finding cannot claim scanner provenance', () => {
  const f = { severity: 'low', confidence: 'likely', category: 'other', source: 'gitleaks', title: 't',
    file: 'a', line: null, scenario: 's', evidence: '', fix: '', refs: [] };
  const r = validate('base-pass', { findings: [f], exec_surface: [], notes: [], limitations: [] });
  assert.strictEqual(r.ok, false);
  f.source = 'manual';
  assert.strictEqual(validate('base-pass', { findings: [f], exec_surface: [], notes: [], limitations: [] }).ok, true);
});
