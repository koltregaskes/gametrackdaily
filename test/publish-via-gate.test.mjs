import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const scriptText = fs.readFileSync(path.join(root, 'scripts/publish-via-gate.sh'), 'utf8');

function extractBetween(text, startMarker, endMarker) {
  const start = text.indexOf(startMarker);
  const end = text.indexOf(endMarker);
  assert.ok(start >= 0 && end > start, `Missing markers ${startMarker} .. ${endMarker}`);
  return text.slice(start + startMarker.length, end);
}

test('publish-via-gate statically approves all PR runs without release-gate-only filter or CLI argjson', () => {
  assert.equal(scriptText.includes('endswith("release-gate.yml"))) | .id'), false);
  assert.equal(scriptText.includes('--argjson'), false);
  assert.equal(scriptText.includes('declare -A'), false);
  assert.match(scriptText, /actions\/runs\/\$\{RUN_ID\}\/approve/);
  assert.match(scriptText, /-f "sha=\$\{HEAD_SHA\}"/);
  assert.match(scriptText, /--slurpfile expected/);
  assert.match(scriptText, /record_approval_cooldown/);
});

test('embedded PR workflow discovery matches all 5 unfiltered PR workflows under PyYAML and stdlib fallback', () => {
  const pyCode = extractBetween(scriptText, '# BEGIN_DISCOVER_PY\n', '# END_DISCOVER_PY');
  const expected = [
    '.github/workflows/launch.yml',
    '.github/workflows/release-gate.yml',
    '.github/workflows/security.yml',
    '.github/workflows/seo.yml',
    '.github/workflows/validate.yml'
  ];

  const normalOut = JSON.parse(execFileSync('python3', ['-c', pyCode], { cwd: root, encoding: 'utf8' }).trim());
  assert.deepEqual(normalOut, expected);

  const stdlibOnlyCode = pyCode.replace('import yaml', 'raise ImportError("forced stdlib fallback")');
  const stdlibOut = JSON.parse(execFileSync('python3', ['-c', stdlibOnlyCode], { cwd: root, encoding: 'utf8' }).trim());
  assert.deepEqual(stdlibOut, expected);
});

test('embedded jq gate evaluator rejects missing workflows, skipped/0-job completions, and handles 160 KB check summaries', () => {
  const jqFilter = extractBetween(scriptText, '# BEGIN_GATE_JQ\n', '# END_GATE_JQ');
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-gate-eval-'));

  const expected = [
    '.github/workflows/launch.yml',
    '.github/workflows/release-gate.yml',
    '.github/workflows/security.yml',
    '.github/workflows/seo.yml',
    '.github/workflows/validate.yml'
  ];

  const evalGate = (runs, checks) => {
    const expFile = path.join(tmpDir, 'expected.json');
    const runsFile = path.join(tmpDir, 'runs.json');
    const checksFile = path.join(tmpDir, 'checks.json');
    fs.writeFileSync(expFile, JSON.stringify(expected));
    fs.writeFileSync(runsFile, JSON.stringify({ workflow_runs: runs }));
    fs.writeFileSync(checksFile, JSON.stringify({ check_runs: checks }));
    return execFileSync(
      'jq',
      ['-rn', '--slurpfile', 'expected', expFile, '--slurpfile', 'runs', runsFile, '--slurpfile', 'checks', checksFile, jqFilter],
      { encoding: 'utf8' }
    ).trim();
  };

  try {
    const baseRuns = expected.map((wfPath, idx) => ({
      id: 1000 + idx,
      workflow_id: 200 + idx,
      name: path.basename(wfPath, '.yml'),
      path: wfPath,
      event: 'pull_request',
      status: 'completed',
      conclusion: 'success',
      check_suite_id: 5000 + idx,
      html_url: `https://example.test/runs/${1000 + idx}`
    }));

    // 1. Missing unregistered expected workflows -> PENDING
    assert.match(evalGate(baseRuns.slice(0, 2), []), /^PENDING\twaiting for PR workflows to register: .*security\.yml/);

    // 2. Completed workflow with 0 job check-runs -> FAIL (workflow file / unapproved expiry guard)
    const partialChecks = baseRuns.slice(0, 4).map((r, idx) => ({
      id: 9000 + idx,
      name: r.name === 'release-gate' ? 'release-gate' : `job-${idx}`,
      status: 'completed',
      conclusion: 'success',
      started_at: '2026-12-25T12:00:00Z',
      check_suite: { id: r.check_suite_id }
    }));
    assert.match(evalGate(baseRuns, partialChecks), /^FAIL\tPR workflow validate .* completed without starting any job check-runs/);

    // 3. Expected PR workflow concluding skipped -> FAIL (cannot weaken expected checks)
    const skippedValidate = baseRuns.map(r => (r.path.endsWith('validate.yml') ? { ...r, conclusion: 'skipped' } : r));
    assert.match(evalGate(skippedValidate, partialChecks), /^FAIL\tPR workflow validate .* finished with completed\/skipped/);

    // 4. All 5 PR workflows + 160 KB check summary (> 128 KiB MAX_ARG_STRLEN) -> PASS
    const hugeSummary = 'x'.repeat(160 * 1024);
    const fullChecks = baseRuns.map((r, idx) => ({
      id: 9000 + idx,
      name: r.name === 'release-gate' ? 'release-gate' : `job-${idx}`,
      status: 'completed',
      conclusion: 'success',
      started_at: '2026-12-25T12:00:00Z',
      output: { title: 'Summary', summary: hugeSummary },
      check_suite: { id: r.check_suite_id }
    }));
    assert.equal(evalGate(baseRuns, fullChecks), 'PASS\tall 5 PR workflows started their jobs and passed');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});
