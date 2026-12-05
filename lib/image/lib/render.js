'use strict';
// review.v1 -> Markdown. Every free-text field is untrusted (may be prompt-injected), so each
// goes through inline() or block(): no HTML, no live links, no injected Markdown structure,
// no terminal control characters. Numbers and schema enums are printed as-is.

const SEV = ['critical', 'high', 'medium', 'low', 'info'];

// C0 (incl. tab/CR/LF, handled before), DEL, C1, bidi embeddings/overrides/isolates.
const CONTROLS = /[\u0000-\u0008\u000B-\u001F\u007F-\u009F\u202a-\u202e\u2066-\u2069]/g;

function defang(s) {
  return s
    .replace(/https:\/\//gi, 'hxxps://')
    .replace(/http:\/\//gi, 'hxxp://')
    .replace(/ftp:\/\//gi, 'fxp://')
    .replace(/file:\/\//gi, 'fxle://')
    .replace(/javascript:/gi, 'javascript[:]')
    .replace(/data:/gi, 'data[:]')
    .replace(/www\./gi, 'www[.]');
}

function inline(s) {
  let t = String(s)
    .replace(/[\r\n\t\u2028\u2029]+/g, ' ')
    .replace(CONTROLS, '')
    .replace(/^\s+/, '');
  // Defang first so the brackets it inserts get escaped below (never live Markdown).
  t = defang(t)
    .replace(/\\/g, '\\\\')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/[|`\[\]*_]/g, (c) => '\\' + c)
    .replace(/^#/, '\\#');
  return t;
}

function block(s) {
  const t = String(s)
    .replace(/\r\n?/g, '\n')
    .replace(/[\u2028\u2029]/g, '\n')
    .replace(/\t/g, ' ')
    .replace(CONTROLS, '');
  return defang(t).split('\n').map((l) => '    ' + l).join('\n');
}

// Table cell: truncate the raw string first (never cut an escape), then escape.
function cell(s) {
  const chars = Array.from(String(s));
  return inline(chars.length > 200 ? chars.slice(0, 200).join('') + '…' : chars.join(''));
}

// {raw} cells are schema enums/numbers, printed as-is; everything else is free text.
const raw = (v) => ({ raw: String(v) });
const row = (cells) => `| ${cells.map((c) => (typeof c === 'object' ? c.raw : cell(c))).join(' | ')} |`;
const table = (head, rows) => [row(head), `| ${head.map(() => '---').join(' | ')} |`, ...rows.map(row)].join('\n');

function findingMd(f, h) {
  const out = [
    `${h} \`${f.id}\` ${f.severity} / ${f.confidence} / ${f.source}: ${inline(f.title)}`,
    '',
    `${inline(f.file)}${f.line == null ? '' : ':' + f.line} (${f.category})`,
    '',
    'Scenario:', '', block(f.scenario), '',
  ];
  if (f.evidence) out.push('Evidence:', '', block(f.evidence), '');
  if (f.fix) out.push('Fix:', '', block(f.fix), '');
  if (f.refs.length) out.push(`Refs: ${f.refs.map(inline).join(', ')}`, '');
  return out.join('\n');
}

const usd = (n) => n.toFixed(2);
const bySeverity = (a, b) => SEV.indexOf(a.severity) - SEV.indexOf(b.severity);
const list = (items, fmt = inline) => (items.length ? items.map((i) => `- ${fmt(i)}`).join('\n') : '- none');

function prSection(pr, findings) {
  const mine = findings.filter((f) => f.target === `pr-${pr.number}`).sort(bySeverity);
  const facts = mine.filter((f) => f.source !== 'manual');
  const claims = mine.filter((f) => f.source === 'manual');
  const out = [
    `## PR #${pr.number}: ${inline(pr.title)}`, '',
    `Author: ${inline(pr.author)}, head: ${inline(pr.head_sha)}, verdict: ${pr.verdict}`, '',
    '### Facts (runner and scanners)', '',
    'Exec-surface files:', list(pr.exec_surface_files), '',
    `Overlaps with: ${pr.overlaps_with.length ? pr.overlaps_with.map((n) => '#' + n).join(', ') : 'none'}`, '',
    'Floor reasons:', list(pr.floor_reasons), '',
    ...(facts.length ? facts.map((f) => findingMd(f, '####')) : ['Scanner findings: none', '']),
    '### Model assessment', '',
    `Model verdict: ${pr.model_verdict}`, '',
    `Scope matches description: ${pr.scope_matches_description ? 'yes' : 'no'}`, '',
    'Out-of-scope files:', list(pr.out_of_scope_files), '',
    'Exec-surface changes (model):', list(pr.exec_surface_changes), '',
    ...(claims.length ? claims.map((f) => findingMd(f, '####')) : ['Model findings: none', '']),
    'Required changes:', list(pr.required_changes), '',
  ];
  if (pr.notes) out.push('Notes:', '', block(pr.notes), '');
  return out.join('\n');
}

function render(r) {
  const o = [];
  o.push(`# Security review: ${inline(r.run.repo)}`, '');
  o.push('## Summary', '');
  o.push(`Base: ${inline(r.run.base_ref)} @ ${inline(r.run.base_sha)}, reviewed ${inline(r.run.reviewed_at)}, cost $${usd(r.run.cost_usd)}`, '');
  o.push(`Headline: ${inline(r.summary.headline)}`, '');
  o.push(`Top risk: ${inline(r.summary.top_risk)}`, '');
  o.push(`Safe to merge: ${r.summary.safe_to_merge.length ? r.summary.safe_to_merge.map((n) => '#' + n).join(', ') : 'none'}`, '');

  o.push('## Tools and limitations', '');
  o.push(r.run.tools.length
    ? table(['Tool', 'Version', 'Status', 'Note'], r.run.tools.map((t) => [t.name, t.version, raw(t.status), t.note]))
    : 'No tools recorded.', '');
  o.push('Passes:', list(r.run.passes, (p) => `${p.id}: ${p.status}, $${usd(p.cost_usd)}, ${p.turns} turns`), '');
  o.push('Limitations:', list(r.run.limitations), '');

  o.push('## PR verdicts', '');
  o.push(r.prs.length
    ? table(['PR', 'Title', 'Author', 'Verdict', 'Findings'], r.prs.map((p) => [
      raw(`#${p.number}`), p.title, p.author,
      raw(p.model_verdict !== p.verdict ? `${p.verdict} (model: ${p.model_verdict})` : p.verdict),
      raw(p.finding_ids.length)]))
    : 'No PRs reviewed.', '');

  o.push('## Base findings', '');
  const base = r.findings.filter((f) => f.target === 'base').sort(bySeverity);
  o.push(base.length ? base.map((f) => findingMd(f, '###')).join('\n') : 'No findings.', '');

  for (const pr of r.prs) o.push(prSection(pr, r.findings));

  o.push('## Exec surface', '');
  o.push(r.exec_surface.length
    ? table(['Path', 'Kind', 'Trigger', 'Note'], r.exec_surface.map((e) => [e.path, raw(e.kind), e.trigger, e.note]))
    : 'None.', '');

  o.push('## Notes', '', list(r.notes), '');
  return o.join('\n');
}

module.exports = { render, inline, block };
