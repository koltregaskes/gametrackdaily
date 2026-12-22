import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';

const yml = fs.readFileSync('.github/workflows/deploy.yml', 'utf8');

test('the deploy is gated before upload', () => {
  assert.ok(yml.indexOf('Gate the Pages artifact') > 0);
  assert.ok(yml.indexOf('Gate the Pages artifact') < yml.indexOf('actions/upload-pages-artifact'));
  assert.match(yml, /skip_gate:\n(.*\n){1,3}\s+default: false/);
});

test('a rehearsal cannot publish or share the production queue, on any branch', () => {
  assert.match(yml, /group: \$\{\{ github\.ref == 'refs\/heads\/main' && inputs\.gate_probe != 'broken' && 'pages' \|\| format\('pages-rehearsal-/);
  assert.match(yml, /\n {2}deploy:\n {4}if: github\.ref == 'refs\/heads\/main' && inputs\.gate_probe != 'broken'/);
});
