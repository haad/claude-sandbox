'use strict';
const fs = require('fs');
const path = require('path');
const Ajv = require('ajv');

const NAMES = ['review', 'base-pass', 'pr-pass'];
const ajv = new Ajv({ allErrors: true, strict: true, allowUnionTypes: true });
const compiled = {};

function get(name) {
  if (!NAMES.includes(name)) throw new Error(`unknown schema: ${name}`);
  if (!compiled[name]) {
    const file = path.join(__dirname, '..', 'schema', `${name}.v1.json`);
    compiled[name] = ajv.compile(JSON.parse(fs.readFileSync(file, 'utf8')));
  }
  return compiled[name];
}

function validate(schemaName, doc) {
  const fn = get(schemaName);
  const ok = fn(doc) === true;
  const errors = ok ? [] : fn.errors.map((e) => {
    const extra = e.params && e.params.additionalProperty ? ` (${e.params.additionalProperty})` : '';
    return `${e.instancePath || '/'} ${e.message}${extra}`;
  });
  return { ok, errors };
}

module.exports = { validate };
