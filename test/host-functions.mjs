import { strict as assert } from 'node:assert';
import { readFileSync } from 'node:fs';
import { instantiate } from '../js/whisk.mjs';

const julia = await instantiate(readFileSync(process.argv[2]), {
  functions: { double: value => value * 2 },
});
assert.equal(julia.exports.call_javascript(), 42);
