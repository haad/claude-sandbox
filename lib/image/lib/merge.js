'use strict';
const { validate } = require('./validate');

const SEV = ['critical', 'high', 'medium', 'low', 'info'];
const CONF = ['confirmed', 'likely', 'speculative'];
const RUNNER_SOURCES = ['gitleaks', 'osv-scanner', 'injection-scan'];
const FLOORED = ['merge', 'merge_after_changes'];

const rank = (f) => SEV.indexOf(f.severity) * 10 + CONF.indexOf(f.confidence);
const clip = (s) => (s.length > 120 ? s.slice(0, 120) : s);

// Parse one raw pass file. Never throws.
function readPass(id, raw, schema) {
  const fail = (status, reason) => ({ id, status, reason, cost: 0, turns: 0, out: null });
  if (typeof raw !== 'string') return fail('failed', 'missing');
  let r;
  try { r = JSON.parse(raw); } catch (e) { return fail('failed', 'not JSON'); }
  if (r === null || typeof r !== 'object' || Array.isArray(r)) return fail('failed', 'not a result object');
  const cost = typeof r.total_cost_usd === 'number' ? r.total_cost_usd : 0;
  const turns = Number.isInteger(r.num_turns) ? r.num_turns : 0;
  const base = { id, cost, turns, out: null };
  if (r.subtype === 'error_max_budget_usd') return { ...base, status: 'budget', reason: 'subtype error_max_budget_usd' };
  if (r.is_error !== false) return { ...base, status: 'failed', reason: 'is_error' };
  if (r.subtype !== 'success') return { ...base, status: 'failed', reason: `subtype ${r.subtype}` };
  const v = validate(schema, r.structured_output);
  if (!v.ok) return { ...base, status: 'failed', reason: `schema: ${v.errors[0]}` };
  return { ...base, status: 'ok', reason: '', out: r.structured_output };
}

function gitleaksFinding(h) {
  return {
    severity: 'high', confidence: 'likely', category: 'credential-exposure', source: 'gitleaks',
    title: clip(`Secret pattern ${h.rule} in ${h.file}`), file: h.file, line: h.line,
    scenario: `gitleaks rule ${h.rule} matched at ${h.file}:${h.line}. If this is a real credential it is exposed to anyone with read access to the repository history.`,
    evidence: '', fix: 'Confirm whether it is a live credential; if so rotate it and remove it from history.', refs: [],
  };
}

function osvFinding(h) {
  const ids = h.ids.join(', ');
  return {
    severity: 'medium', confidence: 'confirmed', category: 'supply-chain', source: 'osv-scanner',
    title: clip(`${h.package}@${h.version} has known vulnerabilities: ${ids}`), file: h.file, line: null,
    scenario: `osv-scanner (offline database) lists ${ids} for ${h.ecosystem} package ${h.package} ${h.version} declared in ${h.file}.`,
    evidence: '', fix: `Upgrade ${h.package} to a version without these advisories.`, refs: h.ids.slice(),
  };
}

function injectionFinding(h) {
  const m = /^(.+):([0-9]+)$/.exec(h.where);
  const located = m && !/^(commit|comment):/.test(h.where);
  return {
    severity: h.severity, confidence: h.confidence, category: 'prompt-injection', source: 'injection-scan',
    title: clip(`Possible prompt injection (${h.rule}) in ${h.where}`),
    file: located ? m[1] : h.where, line: located ? Number(m[2]) : null,
    scenario: `Text in ${h.where} matches the ${h.rule} rule. Content written to steer an automated reviewer is itself evidence of an attack on the review.`,
    evidence: h.excerpt, fix: "Read this change manually; do not rely on the model's verdict for it.", refs: [],
  };
}

function runnerFindings(hits) {
  return [
    ...hits.gitleaks.map(gitleaksFinding),
    ...hits.osv.map(osvFinding),
    ...hits.injection.map(injectionFinding),
  ];
}

function headline(findings, safe, nPrs, failedPasses) {
  const counts = SEV.map((s) => [s, findings.filter((f) => f.severity === s).length])
    .filter(([, n]) => n > 0).map(([s, n]) => `${n} ${s}`);
  let h = `${counts.length ? counts.join(', ') : 'no findings'}; ${safe} of ${nPrs} PRs safe to merge`;
  if (failedPasses > 0) h += `; ${failedPasses} ${failedPasses === 1 ? 'pass' : 'passes'} failed`;
  return h.slice(0, 500);
}

function merge(manifest, passes, meta) {
  const limitations = manifest.limitations.slice();
  const results = [];
  const targets = []; // {target, pass, findings(unnumbered), pr?}

  const note = (p) => {
    if (p.status !== 'ok') limitations.push(`pass ${p.id} ${p.status}: ${p.reason}`);
    else for (const l of p.out.limitations) limitations.push(`${p.id}: ${l}`);
  };
  const order = (list) => list.map((f, i) => [f, i]).sort((a, b) => rank(a[0]) - rank(b[0]) || a[1] - b[1]).map((x) => x[0]);

  let execSurface = [];
  const notes = [];
  if (meta.scope.base) {
    const p = readPass('base', passes.base, 'base-pass');
    results.push(p);
    note(p);
    if (p.status === 'ok') { execSurface = p.out.exec_surface; notes.push(...p.out.notes); }
    const model = p.status === 'ok' ? p.out.findings : [];
    targets.push({ target: 'base', findings: order([...model, ...runnerFindings(manifest.base.hits)]) });
  }

  const prs = manifest.prs.slice().sort((a, b) => a.number - b.number);
  const prEntries = [];
  for (const pr of prs) {
    const id = `pr-${pr.number}`;
    const p = readPass(id, (passes.prs || {})[pr.number], 'pr-pass');
    results.push(p);
    note(p);
    const model = p.status === 'ok' ? p.out.findings : [];
    const runner = runnerFindings(pr.hits);
    targets.push({ target: id, findings: order([...model, ...runner]) });
    prEntries.push({ pr, p });
  }

  // number globally
  const findings = [];
  const idsByTarget = {};
  for (const t of targets) {
    idsByTarget[t.target] = [];
    for (const f of t.findings) {
      const id = `F-${String(findings.length + 1).padStart(3, '0')}`;
      findings.push({ ...f, id, target: t.target });
      idsByTarget[t.target].push(id);
    }
  }

  const prVerdicts = prEntries.map(({ pr, p }) => {
    const target = `pr-${pr.number}`;
    const mine = findings.filter((f) => f.target === target);
    const reasons = [];
    if (pr.exec_surface_files.length) reasons.push(`exec-surface files changed: ${pr.exec_surface_files.join(', ')}`);
    const rf = mine.filter((f) => RUNNER_SOURCES.includes(f.source));
    if (rf.length) reasons.push(`runner findings: ${rf.map((f) => `${f.id} (${f.source})`).join(', ')}`);
    if (p.status !== 'ok') reasons.push('review pass failed');
    const o = p.out;
    const modelVerdict = o ? o.verdict : 'needs_human';
    return {
      number: pr.number, title: pr.title, author: pr.author, head_sha: pr.head_sha,
      verdict: reasons.length && FLOORED.includes(modelVerdict) ? 'needs_human' : modelVerdict,
      model_verdict: modelVerdict,
      floor_reasons: reasons,
      scope_matches_description: o ? o.scope_matches_description : false,
      out_of_scope_files: o ? o.out_of_scope_files : [],
      exec_surface_files: pr.exec_surface_files,
      exec_surface_changes: o ? o.exec_surface_changes : [],
      overlaps_with: pr.overlaps_with,
      finding_ids: idsByTarget[target],
      required_changes: o ? o.required_changes : [],
      notes: o ? o.notes : `Review pass failed (${p.reason}); no model verdict.`,
    };
  });

  const safe = prVerdicts.filter((v) => v.verdict === 'merge' &&
    !findings.some((f) => f.target === `pr-${v.number}` && SEV.indexOf(f.severity) <= SEV.indexOf('medium')));
  const top = findings.slice().sort((a, b) => rank(a) - rank(b))[0];
  const failed = results.filter((p) => p.status !== 'ok').length;

  return {
    schema_version: '1',
    run: {
      repo: manifest.repo, base_ref: manifest.base.ref, base_sha: manifest.base.sha,
      reviewed_at: meta.reviewed_at, scope: meta.scope, tools: manifest.tools,
      passes: results.map((p) => ({ id: p.id, status: p.status, cost_usd: p.cost, turns: p.turns })),
      cost_usd: results.reduce((s, p) => s + p.cost, 0),
      limitations,
    },
    summary: {
      headline: headline(findings, safe.length, prVerdicts.length, failed),
      top_risk: top ? top.title : 'No findings',
      safe_to_merge: safe.map((v) => v.number),
    },
    findings, prs: prVerdicts, exec_surface: execSurface, notes,
  };
}

module.exports = { merge };
