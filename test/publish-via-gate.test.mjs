import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const scriptPath = path.join(root, 'scripts/publish-via-gate.sh');

function readScript() {
  return fs.readFileSync(scriptPath, 'utf8');
}

function extractBetween(text, startMarker, endMarker) {
  const start = text.indexOf(startMarker);
  const end = text.indexOf(endMarker);
  assert.ok(start >= 0 && end > start, `Missing markers ${startMarker.trim()} .. ${endMarker.trim()}`);
  return text.slice(start + startMarker.length, end);
}

function extractRefreshFn(text) {
  if (text.includes('# BEGIN_REFRESH_FN\n')) {
    return extractBetween(text, '# BEGIN_REFRESH_FN\n', '# END_REFRESH_FN');
  }
  const m = text.match(/refresh_local_head_and_diff\(\)\s*\{[\s\S]*?\n\}/);
  assert.ok(m, 'Could not locate refresh_local_head_and_diff function');
  return m[0];
}

const REPO = 'koltregaskes/gametrackdaily';
const BRANCH = 'bot/publish-refresh-games-news';
const HEAD_SHA = 'b2e007909e8080366285ae251f8b6d9cbbaf5fd3';
const BASE_SHA = '324371a0b23c129103252f0c89517f6022d9de2d';
const PREV_SHA = '1111111111111111111111111111111111111111';
const OTHER_SHA = '9999999999999999999999999999999999999999';
const PR_NUM = 49;

const EXPECTED_WORKFLOW_JOBS = [
  { path: '.github/workflows/launch.yml', required_jobs: ['launch'] },
  { path: '.github/workflows/release-gate.yml', required_jobs: ['release-gate'] },
  { path: '.github/workflows/security.yml', required_jobs: ['security'] },
  { path: '.github/workflows/seo.yml', required_jobs: ['seo'] },
  { path: '.github/workflows/validate.yml', required_jobs: ['validate'] }
];

function runDiscovery(extraEnv = {}) {
  const pyCode = extractBetween(readScript(), '# BEGIN_DISCOVER_PY\n', '# END_DISCOVER_PY');
  return spawnSync('python3', ['-c', pyCode], {
    cwd: root,
    encoding: 'utf8',
    env: { ...process.env, ...extraEnv }
  });
}

function makeGateHarness(tmpDir, extraDiscoverEnv = {}) {
  const disc = runDiscovery(extraDiscoverEnv);
  assert.equal(disc.status, 0, `Discovery failed: ${disc.stderr}`);
  const expectedObj = JSON.parse(disc.stdout.trim());
  const jqFilter = extractBetween(readScript(), '# BEGIN_GATE_JQ\n', '# END_GATE_JQ');

  return ({ runs, checks, statuses = [], expectedOverride = null }) => {
    const expFile = path.join(tmpDir, 'expected.json');
    const runsFile = path.join(tmpDir, 'runs.json');
    const checksFile = path.join(tmpDir, 'checks.json');
    const statusesFile = path.join(tmpDir, 'statuses.json');
    fs.writeFileSync(expFile, JSON.stringify(expectedOverride ?? expectedObj));
    fs.writeFileSync(runsFile, JSON.stringify({ workflow_runs: runs }));
    fs.writeFileSync(checksFile, JSON.stringify({ check_runs: checks }));
    fs.writeFileSync(statusesFile, JSON.stringify({ statuses }));
    return execFileSync(
      'jq',
      [
        '-rn',
        '--arg', 'head_sha', HEAD_SHA,
        '--arg', 'repo', REPO,
        '--arg', 'branch', BRANCH,
        '--arg', 'base', 'main',
        '--arg', 'pr_num', String(PR_NUM),
        '--slurpfile', 'expected', expFile,
        '--slurpfile', 'runs', runsFile,
        '--slurpfile', 'checks', checksFile,
        '--slurpfile', 'statuses', statusesFile,
        jqFilter
      ],
      { encoding: 'utf8' }
    ).trim();
  };
}

function buildPassingFixture() {
  const runs = EXPECTED_WORKFLOW_JOBS.map((spec, idx) => ({
    id: 1000 + idx,
    workflow_id: 200 + idx,
    name: path.basename(spec.path, '.yml'),
    path: spec.path,
    event: 'pull_request',
    status: 'completed',
    conclusion: 'success',
    head_sha: HEAD_SHA,
    head_branch: BRANCH,
    repository: { full_name: REPO },
    head_repository: { full_name: REPO },
    pull_requests: [
      {
        number: PR_NUM,
        base: { ref: 'main', repo: { full_name: REPO, url: `https://api.github.com/repos/${REPO}` } },
        head: { ref: BRANCH, sha: HEAD_SHA, repo: { full_name: REPO, url: `https://api.github.com/repos/${REPO}` } }
      }
    ],
    check_suite_id: 5000 + idx,
    html_url: `https://example.test/runs/${1000 + idx}`
  }));

  const checks = [];
  let cid = 9000;
  for (let i = 0; i < EXPECTED_WORKFLOW_JOBS.length; i += 1) {
    for (const jobName of EXPECTED_WORKFLOW_JOBS[i].required_jobs) {
      checks.push({
        id: cid++,
        name: jobName,
        status: 'completed',
        conclusion: 'success',
        started_at: '2026-12-25T12:00:00Z',
        app: { slug: 'github-actions' },
        check_suite: { id: 5000 + i }
      });
    }
  }
  return { runs, checks };
}

test('(1) mandatory workflow jobs must all exist and conclude success; skipped or neutral jobs fail unless explicitly named', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-gate-t1-'));
  try {
    const evalGate = makeGateHarness(tmpDir);
    const { runs, checks } = buildPassingFixture();

    assert.match(evalGate({ runs, checks }), /^PASS\t/);

    const missingWfRuns = runs.filter(r => r.path !== '.github/workflows/validate.yml');
    assert.match(evalGate({ runs: missingWfRuns, checks }), /^PENDING\t.*validate\.yml/);

    const skippedJobChecks = checks.map(c => (c.name === 'validate' ? { ...c, conclusion: 'skipped' } : c));
    assert.match(evalGate({ runs, checks: skippedJobChecks }), /^FAIL\t.*validate.*skipped/i);

    const neutralJobChecks = checks.map(c => (c.name === 'security' ? { ...c, conclusion: 'neutral' } : c));
    assert.match(evalGate({ runs, checks: neutralJobChecks }), /^FAIL\t.*security.*neutral/i);

    const wrongJobNameChecks = checks.map(c => (c.name === 'seo' ? { ...c, name: 'unexpected-helper' } : c));
    assert.match(evalGate({ runs, checks: wrongJobNameChecks }), /^FAIL\t.*seo/);

    const evalWithAllow = makeGateHarness(tmpDir, {
      GATE_ALLOWED_SKIP_WORKFLOW_JOBS: '.github/workflows/seo.yml#seo'
    });
    const seoSkipped = checks.map(c => (c.name === 'seo' ? { ...c, conclusion: 'skipped' } : c));
    assert.match(evalWithAllow({ runs, checks: seoSkipped }), /^PASS\t/);
    const seoNeutral = checks.map(c => (c.name === 'seo' ? { ...c, conclusion: 'neutral' } : c));
    assert.match(evalWithAllow({ runs, checks: seoNeutral }), /^FAIL\t.*seo.*neutral/i);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(2) every check-run and commit status on HEAD outside chosen workflow suites is evaluated', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-gate-t2-'));
  try {
    const evalGate = makeGateHarness(tmpDir);
    const { runs, checks } = buildPassingFixture();

    assert.match(
      evalGate({
        runs,
        checks: [
          ...checks,
          { id: 9901, name: 'external-security-scan', status: 'completed', conclusion: 'failure', app: { slug: 'third-party-ci' }, check_suite: { id: 99999 } }
        ]
      }),
      /^FAIL\t.*external-security-scan/
    );

    assert.match(
      evalGate({
        runs,
        checks: [
          ...checks,
          { id: 9902, name: 'deploy-preview', status: 'in_progress', conclusion: null, app: { slug: 'third-party-ci' }, check_suite: { id: 99998 } }
        ]
      }),
      /^PENDING\t.*deploy-preview/
    );

    assert.match(
      evalGate({
        runs,
        checks: [
          ...checks,
          { id: 9903, name: 'unlisted-bot', status: 'completed', conclusion: 'skipped', app: { slug: 'other-app' }, check_suite: { id: 99997 } }
        ]
      }),
      /^FAIL\t.*unlisted-bot/
    );

    assert.match(
      evalGate({
        runs,
        checks: [
          ...checks,
          { id: 9904, name: 'CodeRabbit', status: 'completed', conclusion: 'skipped', app: { slug: 'coderabbitai' }, check_suite: { id: 99996 } }
        ]
      }),
      /^PASS\t/
    );
    assert.match(
      evalGate({
        runs,
        checks: [
          ...checks,
          { id: 9905, name: 'CodeRabbit', status: 'completed', conclusion: 'skipped', app: { slug: 'github-actions' }, check_suite: { id: 99995 } }
        ]
      }),
      /^FAIL\t.*CodeRabbit/
    );
    assert.match(
      evalGate({
        runs,
        checks: [
          ...checks,
          { id: 9906, name: 'CodeRabbit', status: 'in_progress', conclusion: null, app: { slug: 'coderabbitai' }, check_suite: { id: 99996 } }
        ]
      }),
      /^PENDING\t.*CodeRabbit/
    );

    assert.match(
      evalGate({
        runs,
        checks,
        statuses: [{ id: 10, context: 'ci/commit-status', state: 'failure' }]
      }),
      /^FAIL\t.*ci\/commit-status/
    );
    assert.match(
      evalGate({
        runs,
        checks,
        statuses: [{ id: 11, context: 'ci/commit-status', state: 'pending' }]
      }),
      /^PENDING\t.*ci\/commit-status/
    );

    const hugeSummary = 'x'.repeat(160 * 1024);
    const hugeChecks = checks.map(c => (c.name === 'release-gate' ? { ...c, output: { title: 'Gate', summary: hugeSummary } } : c));
    assert.match(
      evalGate({
        runs,
        checks: hugeChecks,
        statuses: [
          { id: 11, context: 'ci/commit-status', state: 'pending' },
          { id: 12, context: 'ci/commit-status', state: 'success' }
        ]
      }),
      /^PASS\t/
    );
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(3) head-SHA continuity and pre-merge PR state decisions execute actual Bash functions and reject changed heads, sync expiry, and failed reads', () => {
  const scriptText = readScript();
  const pollFn = extractBetween(scriptText, '# BEGIN_POLL_PR_FN\n', '# END_POLL_PR_FN');
  const preMergeFn = extractBetween(scriptText, '# BEGIN_PRE_MERGE_FN\n', '# END_PRE_MERGE_FN');
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gate-head-t3-'));

  try {
    const evalPoll = ({ pullRc = 0, pullObj = undefined, expectedSha = HEAD_SHA, prevSha = '', syncWait = 0 }) => {
      const pullFile = path.join(tmpDir, 'pull.json');
      if (pullObj === undefined) {
        fs.rmSync(pullFile, { force: true });
      } else if (pullObj === null) {
        fs.writeFileSync(pullFile, '{malformed-json');
      } else {
        fs.writeFileSync(pullFile, JSON.stringify(pullObj));
      }
      const bashScript = `
set -euo pipefail
EXPECTED_SHA=${JSON.stringify(expectedSha)}
${pollFn}
OUT="$(evaluate_poll_pr_state ${JSON.stringify(String(pullRc))} ${JSON.stringify(pullFile)} "\${EXPECTED_SHA}" ${JSON.stringify(prevSha)} ${JSON.stringify(String(syncWait))} "main" ${JSON.stringify(BRANCH)} ${JSON.stringify(REPO)})"
if [ "\${EXPECTED_SHA}" != ${JSON.stringify(expectedSha)} ]; then
  echo "EXPECTED_SHA_MUTATED" >&2
  exit 99
fi
printf '%s\n' "\${OUT}"
`;
      const res = spawnSync('bash', ['-c', bashScript], { encoding: 'utf8' });
      assert.equal(res.status, 0, `evaluate_poll_pr_state failed: ${res.stderr}`);
      return res.stdout.trim();
    };

    const evalPreMerge = ({ pullRc = 0, pullObj = undefined, expectedSha = HEAD_SHA }) => {
      const pullFile = path.join(tmpDir, 'pull_pre_merge.json');
      if (pullObj === undefined) {
        fs.rmSync(pullFile, { force: true });
      } else if (pullObj === null) {
        fs.writeFileSync(pullFile, '{corrupt-json');
      } else {
        fs.writeFileSync(pullFile, JSON.stringify(pullObj));
      }
      const bashScript = `
set -euo pipefail
EXPECTED_SHA=${JSON.stringify(expectedSha)}
${preMergeFn}
OUT="$(evaluate_pre_merge_state ${JSON.stringify(String(pullRc))} ${JSON.stringify(pullFile)} "\${EXPECTED_SHA}" "main" ${JSON.stringify(BRANCH)} ${JSON.stringify(REPO)})"
if [ "\${EXPECTED_SHA}" != ${JSON.stringify(expectedSha)} ]; then
  echo "EXPECTED_SHA_MUTATED" >&2
  exit 99
fi
printf '%s\n' "\${OUT}"
`;
      const res = spawnSync('bash', ['-c', bashScript], { encoding: 'utf8' });
      assert.equal(res.status, 0, `evaluate_pre_merge_state failed: ${res.stderr}`);
      return res.stdout.trim();
    };

    const validPr = {
      number: PR_NUM,
      state: 'open',
      draft: false,
      merged: false,
      mergeable: true,
      mergeable_state: 'clean',
      head: { sha: HEAD_SHA, ref: BRANCH, repo: { full_name: REPO } },
      base: { ref: 'main', repo: { full_name: REPO } }
    };

    assert.match(evalPoll({ pullRc: 1, pullObj: validPr, syncWait: 3 }), /^RETRY_POLL\t3\t/);
    assert.match(evalPoll({ pullRc: 0, pullObj: null, syncWait: 3 }), /^RETRY_POLL\t3\t/);
    assert.match(evalPoll({ pullObj: validPr, prevSha: PREV_SHA, syncWait: 4 }), /^PROCEED\t0\t/);
    assert.match(
      evalPoll({ pullObj: { ...validPr, head: { ...validPr.head, sha: OTHER_SHA } }, prevSha: PREV_SHA, syncWait: 4 }),
      /^ABORT\t0\t.*head SHA/i
    );
    assert.match(
      evalPoll({ pullObj: { ...validPr, head: { ...validPr.head, sha: PREV_SHA } }, prevSha: PREV_SHA, syncWait: 2 }),
      /^WAIT_SYNC\t1\t/
    );
    assert.match(
      evalPoll({ pullObj: { ...validPr, head: { ...validPr.head, sha: PREV_SHA } }, prevSha: PREV_SHA, syncWait: 0 }),
      /^ABORT\t0\t.*head SHA/i
    );
    assert.match(evalPoll({ pullObj: { ...validPr, base: { ...validPr.base, ref: 'develop' } } }), /^ABORT\t0\t/);
    assert.match(evalPoll({ pullObj: { ...validPr, draft: true } }), /^ABORT\t0\t/);
    assert.match(evalPoll({ pullObj: { ...validPr, state: 'closed' } }), /^ABORT\t0\t/);
    assert.match(evalPoll({ pullObj: { ...validPr, mergeable_state: 'dirty' } }), /^ABORT\t0\t/);
    assert.match(evalPoll({ pullObj: { ...validPr, mergeable_state: 'behind' } }), /^BEHIND\t0\t/);

    assert.match(evalPreMerge({ pullRc: 1, pullObj: validPr }), /^RETRY_POLL\t/);
    assert.match(evalPreMerge({ pullRc: 0, pullObj: undefined }), /^RETRY_POLL\t/);
    assert.match(evalPreMerge({ pullRc: 0, pullObj: null }), /^RETRY_POLL\t/);
    assert.match(
      evalPreMerge({ pullObj: { ...validPr, head: { ...validPr.head, sha: PREV_SHA } } }),
      /^ABORT\t.*head/i
    );
    assert.match(evalPreMerge({ pullObj: { ...validPr, mergeable_state: 'dirty' } }), /^ABORT\t/);
    assert.match(evalPreMerge({ pullObj: { ...validPr, mergeable: false, mergeable_state: 'clean' } }), /^ABORT\t/);
    assert.match(evalPreMerge({ pullObj: { ...validPr, mergeable_state: 'behind' } }), /^BEHIND\t/);
    assert.match(evalPreMerge({ pullObj: { ...validPr, mergeable_state: 'unknown' } }), /^RETRY_SYNC\t/);
    assert.match(evalPreMerge({ pullObj: { ...validPr, mergeable_state: 'blocked' } }), /^RETRY_SYNC\t/);
    assert.match(evalPreMerge({ pullObj: { ...validPr, mergeable: null, mergeable_state: 'clean' } }), /^RETRY_SYNC\t/);
    assert.match(evalPreMerge({ pullObj: validPr }), /^MERGE\t/);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(4) workflow discovery fails closed on broken/unreadable files and evaluates path, branch, and type filters', () => {
  const scriptText = readScript();
  assert.equal(scriptText.includes('printf \'[".github/workflows/release-gate.yml"]\\n\''), false, 'Must not fail open to release-gate-only fallback');

  const realDisc = runDiscovery();
  assert.equal(realDisc.status, 0, realDisc.stderr);
  const parsedReal = JSON.parse(realDisc.stdout.trim());
  assert.deepEqual(parsedReal.workflows, EXPECTED_WORKFLOW_JOBS);
  const stdlibReal = runDiscovery({ GATE_FORCE_STDLIB_YAML: '1' });
  assert.equal(stdlibReal.status, 0, stdlibReal.stderr);
  assert.deepEqual(JSON.parse(stdlibReal.stdout.trim()), parsedReal);
  assert.deepEqual(parsedReal.allowed_skip_workflow_jobs, []);
  assert.deepEqual(parsedReal.allowed_skip_external_checks, [{ app: 'coderabbitai', name: 'CodeRabbit' }]);

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-disc-t4-'));
  try {
    const wfDir = path.join(tmpDir, 'workflows');
    fs.mkdirSync(wfDir, { recursive: true });
    fs.copyFileSync(path.join(root, '.github/workflows/release-gate.yml'), path.join(wfDir, 'release-gate.yml'));

    fs.writeFileSync(
      path.join(wfDir, 'data-contract.yml'),
      [
        'name: Data contract',
        'on:',
        '  pull_request:',
        '    branches: [main]',
        '    paths:',
        '      - "data/**"',
        'jobs:',
        '  verify-data:',
        '    runs-on: ubuntu-latest',
        '    steps:',
        '      - run: echo ok'
      ].join('\n')
    );

    const changedMatch = path.join(tmpDir, 'changed-match.txt');
    fs.writeFileSync(changedMatch, 'data/games-news.json\nrss.xml\n');
    const matchRes = runDiscovery({
      GATE_WF_DIR: wfDir,
      GATE_CHANGED_FILES_FILE: changedMatch,
      GATE_BASE_BRANCH: 'main',
      GATE_PR_EVENT_TYPE: 'opened'
    });
    assert.equal(matchRes.status, 0, matchRes.stderr);
    assert.deepEqual(
      JSON.parse(matchRes.stdout.trim()).workflows.map(w => w.path),
      ['.github/workflows/data-contract.yml', '.github/workflows/release-gate.yml']
    );

    const changedNonMatch = path.join(tmpDir, 'changed-nonmatch.txt');
    fs.writeFileSync(changedNonMatch, 'docs/notes.md\n');
    const nonMatchRes = runDiscovery({
      GATE_WF_DIR: wfDir,
      GATE_CHANGED_FILES_FILE: changedNonMatch,
      GATE_BASE_BRANCH: 'main',
      GATE_PR_EVENT_TYPE: 'opened'
    });
    assert.equal(nonMatchRes.status, 0, nonMatchRes.stderr);
    assert.deepEqual(
      JSON.parse(nonMatchRes.stdout.trim()).workflows.map(w => w.path),
      ['.github/workflows/release-gate.yml']
    );

    fs.writeFileSync(path.join(wfDir, 'malformed.yml'), 'on: [pull_request\njobs: :\n');
    const badYamlRes = runDiscovery({ GATE_WF_DIR: wfDir, GATE_CHANGED_FILES_FILE: changedMatch });
    assert.notEqual(badYamlRes.status, 0, 'Malformed YAML workflow must fail closed');
    const badYamlStdlib = runDiscovery({ GATE_WF_DIR: wfDir, GATE_CHANGED_FILES_FILE: changedMatch, GATE_FORCE_STDLIB_YAML: '1' });
    assert.notEqual(badYamlStdlib.status, 0, 'Malformed YAML workflow must fail closed without PyYAML');
    fs.unlinkSync(path.join(wfDir, 'malformed.yml'));

    fs.writeFileSync(path.join(wfDir, 'corrupt.yml'), Buffer.from([0xff, 0xfe, 0x00, 0x81]));
    const corruptRes = runDiscovery({ GATE_WF_DIR: wfDir, GATE_CHANGED_FILES_FILE: changedMatch });
    assert.notEqual(corruptRes.status, 0, 'Unreadable/corrupt workflow must fail closed');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(5) open PR reuse validates base is main and approval selector binds PR, repo, branch, SHA, and trusted workflows', () => {
  const scriptText = readScript();
  const selectPrJq = extractBetween(scriptText, '# BEGIN_SELECT_PR_JQ\n', '# END_SELECT_PR_JQ');
  const approveJq = extractBetween(scriptText, '# BEGIN_APPROVE_FILTER_JQ\n', '# END_APPROVE_FILTER_JQ');

  const evalSelectPr = pulls =>
    execFileSync(
      'jq',
      ['-r', '--arg', 'repo', REPO, '--arg', 'branch', BRANCH, '--arg', 'base', 'main', selectPrJq],
      { input: JSON.stringify(pulls), encoding: 'utf8' }
    ).trim();

  assert.match(
    evalSelectPr([
      {
        number: 77,
        draft: false,
        base: { ref: 'develop', repo: { full_name: REPO } },
        head: { ref: BRANCH, sha: HEAD_SHA, repo: { full_name: REPO } }
      }
    ]),
    /^FAIL\t.*develop/
  );

  assert.match(
    evalSelectPr([
      {
        number: 78,
        draft: true,
        base: { ref: 'main', repo: { full_name: REPO } },
        head: { ref: BRANCH, sha: HEAD_SHA, repo: { full_name: REPO } }
      }
    ]),
    /^FAIL\t.*draft/i
  );

  assert.equal(
    evalSelectPr([
      {
        number: 49,
        draft: false,
        base: { ref: 'main', repo: { full_name: REPO } },
        head: { ref: BRANCH, sha: HEAD_SHA, repo: { full_name: REPO } }
      }
    ]),
    `REUSE\t49\t${HEAD_SHA}`
  );

  assert.equal(evalSelectPr([]), 'CREATE');

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-approve-t5-'));
  try {
    const disc = runDiscovery();
    const expFile = path.join(tmpDir, 'expected.json');
    const runsFile = path.join(tmpDir, 'runs.json');
    fs.writeFileSync(expFile, disc.stdout.trim());

    const evalApprove = runs => {
      fs.writeFileSync(runsFile, JSON.stringify({ workflow_runs: runs }));
      return execFileSync(
        'jq',
        [
          '-rn',
          '--arg', 'head_sha', HEAD_SHA,
          '--arg', 'repo', REPO,
          '--arg', 'branch', BRANCH,
          '--arg', 'base', 'main',
          '--arg', 'pr_num', String(PR_NUM),
          '--slurpfile', 'expected', expFile,
          '--slurpfile', 'runs', runsFile,
          approveJq
        ],
        { encoding: 'utf8' }
      ).trim();
    };

    const foreignRun = {
      id: 7001,
      workflow_id: 201,
      path: '.github/workflows/validate.yml',
      event: 'pull_request',
      status: 'action_required',
      conclusion: 'action_required',
      head_sha: HEAD_SHA,
      head_branch: 'other-branch',
      repository: { full_name: REPO },
      head_repository: { full_name: REPO },
      pull_requests: [
        {
          number: 999,
          base: { ref: 'main', repo: { url: `https://api.github.com/repos/${REPO}` } },
          head: { ref: 'other-branch', sha: HEAD_SHA, repo: { url: `https://api.github.com/repos/${REPO}` } }
        }
      ]
    };
    assert.equal(evalApprove([foreignRun]), '');

    const untrustedRun = {
      ...foreignRun,
      id: 7002,
      path: '.github/workflows/untrusted.yml',
      head_branch: BRANCH,
      pull_requests: [
        {
          number: PR_NUM,
          base: { ref: 'main', repo: { url: `https://api.github.com/repos/${REPO}` } },
          head: { ref: BRANCH, sha: HEAD_SHA, repo: { url: `https://api.github.com/repos/${REPO}` } }
        }
      ]
    };
    assert.match(evalApprove([untrustedRun]), /^UNTRUSTED\t7002\t/);

    const trustedRun = {
      ...untrustedRun,
      id: 7003,
      path: '.github/workflows/validate.yml'
    };
    assert.equal(evalApprove([trustedRun]), 'APPROVE\t7003\t.github/workflows/validate.yml');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(6) R1 & R4: duplicate required-job multiplicity and distinct same-named check-runs never conceal missing or failed results', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-r1-r4-'));
  try {
    const evalGate = makeGateHarness(tmpDir);
    const { runs, checks } = buildPassingFixture();
    const disc = JSON.parse(runDiscovery().stdout.trim());

    const dupExpected = {
      ...disc,
      workflows: disc.workflows.map(w =>
        w.path === '.github/workflows/validate.yml' ? { ...w, required_jobs: ['test', 'test'] } : w
      )
    };
    const oneTestChecks = checks.map(c => (c.name === 'validate' ? { ...c, name: 'test' } : c));
    assert.match(evalGate({ runs, checks: oneTestChecks, expectedOverride: dupExpected }), /^FAIL\t.*test/);

    const twoTestChecks = [
      ...oneTestChecks,
      { id: 9888, name: 'test', status: 'completed', conclusion: 'success', app: { slug: 'github-actions' }, check_suite: { id: 5004 } }
    ];
    assert.match(evalGate({ runs, checks: twoTestChecks, expectedOverride: dupExpected }), /^FAIL\t.*test/);

    const dupValidateChecks = [
      ...checks,
      { id: 9889, name: 'validate', status: 'completed', conclusion: 'success', app: { slug: 'github-actions' }, check_suite: { id: 5004 } }
    ];
    assert.match(evalGate({ runs, checks: dupValidateChecks }), /^FAIL\t.*validate/);

    assert.match(
      evalGate({
        runs,
        checks: [
          ...checks,
          { id: 0, name: 'scan', status: 'completed', conclusion: 'failure', app: { slug: 'ci' }, check_suite: { id: 99 } },
          { id: 1, name: 'scan', status: 'completed', conclusion: 'success', app: { slug: 'ci' }, check_suite: { id: 99 } }
        ]
      }),
      /^FAIL\t.*scan/
    );

    const wfDir = path.join(tmpDir, 'workflows');
    fs.mkdirSync(wfDir, { recursive: true });
    fs.copyFileSync(path.join(root, '.github/workflows/release-gate.yml'), path.join(wfDir, 'release-gate.yml'));
    fs.writeFileSync(
      path.join(wfDir, 'dup-jobs.yml'),
      [
        'name: Duplicate job names',
        'on: [pull_request]',
        'jobs:',
        '  first:',
        '    name: test',
        '    runs-on: ubuntu-latest',
        '    steps: [{ run: echo 1 }]',
        '  second:',
        '    name: test',
        '    runs-on: ubuntu-latest',
        '    steps: [{ run: echo 2 }]'
      ].join('\n')
    );
    assert.notEqual(runDiscovery({ GATE_WF_DIR: wfDir }).status, 0, 'Duplicate static job display names must fail discovery');

    fs.writeFileSync(
      path.join(wfDir, 'dup-jobs.yml'),
      [
        'name: Matrix name collision',
        'on: [pull_request]',
        'jobs:',
        '  build:',
        '    name: build (${{ matrix.tier }})',
        '    runs-on: ubuntu-latest',
        '    strategy:',
        '      matrix:',
        '        tier: [fast]',
        '        shard: [1, 2]',
        '    steps: [{ run: echo 1 }]'
      ].join('\n')
    );
    assert.notEqual(runDiscovery({ GATE_WF_DIR: wfDir }).status, 0, 'Matrix display-name collision must fail discovery');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(7) R2: refresh_local_head_and_diff propagates fetch, rebase, rev-parse, and diff failures under if ! without mistaking errors for no-change', () => {
  const refreshFn = extractRefreshFn(readScript());
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-r2-'));

  const runSimulatedRefresh = failStep => {
    const workTmp = fs.mkdtempSync(path.join(tmpDir, 'case-'));
    const harness = `
set -euo pipefail
BASE_BRANCH="main"
TMP_DIR=${JSON.stringify(workTmp)}
FAIL_STEP=${JSON.stringify(failStep)}
HEAD_OUT=${JSON.stringify(failStep === 'no_changes' ? BASE_SHA : HEAD_SHA)}
BASE_OUT=${JSON.stringify(BASE_SHA)}

git() {
  case "$1" in
    fetch)
      [ "\${FAIL_STEP}" = "fetch" ] && return 1
      return 0
      ;;
    rebase)
      if [ "\${2:-}" = "--abort" ]; then return 0; fi
      [ "\${FAIL_STEP}" = "rebase" ] && return 1
      return 0
      ;;
    rev-parse)
      for arg in "$@"; do
        if [ "\${arg}" = "HEAD" ]; then
          [ "\${FAIL_STEP}" = "rev_head" ] && return 1
          printf '%s\\n' "\${HEAD_OUT}"
          return 0
        fi
        if [ "\${arg}" = "origin/main" ]; then
          [ "\${FAIL_STEP}" = "rev_base" ] && return 1
          printf '%s\\n' "\${BASE_OUT}"
          return 0
        fi
      done
      return 1
      ;;
    diff)
      if [ "\${4:-}" = "--" ]; then
        [ "\${FAIL_STEP}" = "diff_workflows" ] && return 1
        printf ''
        return 0
      fi
      [ "\${FAIL_STEP}" = "diff_files" ] && return 1
      printf 'data/games-news.json\\n'
      return 0
      ;;
  esac
  return 1
}

${refreshFn}

if ! refresh_local_head_and_diff; then
  printf 'ERROR\\n'
  exit 0
fi
printf 'OK:%s:%s\\n' "\${REFRESH_RESULT:-UNSET}" "\${EXPECTED_SHA:-UNSET}"
`;
    return spawnSync('bash', ['-c', harness], { encoding: 'utf8' });
  };

  try {
    for (const errCase of ['fetch', 'rebase', 'rev_head', 'rev_base', 'diff_files', 'diff_workflows']) {
      const res = runSimulatedRefresh(errCase);
      assert.equal(res.status, 0, `${errCase} harness exited unexpectedly: ${res.stderr}`);
      assert.equal(res.stdout.trim(), 'ERROR', `Simulated ${errCase} failure must return non-zero error under if ! (got ${res.stdout.trim()})`);
    }

    const noChangeRes = runSimulatedRefresh('no_changes');
    assert.equal(noChangeRes.stdout.trim(), `OK:NO_CHANGES:${BASE_SHA}`);

    const readyRes = runSimulatedRefresh('none');
    assert.equal(readyRes.stdout.trim(), `OK:READY:${HEAD_SHA}`);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(8) R3: mandatory external check-runs and commit-status contexts must register and conclude success before PASS', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-r3-'));
  try {
    const evalWithMandatoryExt = makeGateHarness(tmpDir, {
      GATE_REQUIRED_EXTERNAL_CHECKS: 'vercel#Vercel Preview',
      GATE_REQUIRED_STATUS_CONTEXTS: 'ci/external-status'
    });
    const { runs, checks } = buildPassingFixture();

    assert.match(evalWithMandatoryExt({ runs, checks }), /^PENDING\t.*vercel#Vercel Preview/);

    const spoofedChecks = [
      ...checks,
      { id: 9950, name: 'Vercel Preview', status: 'completed', conclusion: 'success', app: { slug: 'github-actions' }, check_suite: { id: 99991 } }
    ];
    assert.match(evalWithMandatoryExt({ runs, checks: spoofedChecks }), /^PENDING\t.*vercel#Vercel Preview/);

    const withVercelChecks = [
      ...checks,
      { id: 9951, name: 'Vercel Preview', status: 'completed', conclusion: 'success', app: { slug: 'vercel' }, check_suite: { id: 99992 } }
    ];
    assert.match(evalWithMandatoryExt({ runs, checks: withVercelChecks, statuses: [] }), /^PENDING\t.*ci\/external-status/);

    const failedVercelChecks = [
      ...checks,
      { id: 9952, name: 'Vercel Preview', status: 'completed', conclusion: 'skipped', app: { slug: 'vercel' }, check_suite: { id: 99992 } }
    ];
    assert.match(evalWithMandatoryExt({ runs, checks: failedVercelChecks, statuses: [{ id: 1, context: 'ci/external-status', state: 'success' }] }), /^FAIL\t.*Vercel Preview/);

    assert.match(
      evalWithMandatoryExt({
        runs,
        checks: withVercelChecks,
        statuses: [{ id: 1, context: 'ci/external-status', state: 'success' }]
      }),
      /^PASS\t/
    );

    assert.notEqual(runDiscovery({ GATE_REQUIRED_EXTERNAL_CHECKS: 'missing-hash-separator' }).status, 0);
    assert.notEqual(runDiscovery({ GATE_REQUIRED_EXTERNAL_CHECKS: 'coderabbitai#CodeRabbit' }).status, 0);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(9) R5: superseded workflow suites are excluded when a newer replacement succeeds, while current failures and external failures still fail', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-r5-'));
  try {
    const evalGate = makeGateHarness(tmpDir);
    const { runs, checks } = buildPassingFixture();
    const validateRun = runs.find(r => r.path === '.github/workflows/validate.yml');

    const olderFailedRun = { ...validateRun, id: 999, check_suite_id: 4999, conclusion: 'failure' };
    const olderFailedCheck = {
      id: 8999,
      name: 'validate',
      status: 'completed',
      conclusion: 'failure',
      started_at: '2026-12-25T11:55:00Z',
      app: { slug: 'github-actions' },
      check_suite: { id: 4999 }
    };
    assert.match(
      evalGate({
        runs: [olderFailedRun, ...runs],
        checks: [olderFailedCheck, ...checks]
      }),
      /^PASS\t/
    );

    const newerFailedRun = { ...validateRun, id: 1099, check_suite_id: 5099, conclusion: 'failure' };
    const newerFailedCheck = {
      id: 9999,
      name: 'validate',
      status: 'completed',
      conclusion: 'failure',
      started_at: '2026-12-25T12:05:00Z',
      app: { slug: 'github-actions' },
      check_suite: { id: 5099 }
    };
    assert.match(
      evalGate({
        runs: [...runs, newerFailedRun],
        checks: [...checks, newerFailedCheck]
      }),
      /^FAIL\t/
    );

    const newerRunningRun = { ...validateRun, id: 1100, check_suite_id: 5100, status: 'in_progress', conclusion: null };
    const newerRunningCheck = {
      id: 10000,
      name: 'validate',
      status: 'in_progress',
      conclusion: null,
      started_at: '2026-12-25T12:06:00Z',
      app: { slug: 'github-actions' },
      check_suite: { id: 5100 }
    };
    assert.match(
      evalGate({
        runs: [...runs, newerRunningRun],
        checks: [...checks, newerRunningCheck]
      }),
      /^PENDING\t/
    );

    assert.match(
      evalGate({
        runs: [olderFailedRun, ...runs],
        checks: [
          olderFailedCheck,
          ...checks,
          { id: 10001, name: 'independent-audit', status: 'completed', conclusion: 'failure', app: { slug: 'ext-ci' }, check_suite: { id: 88888 } }
        ]
      }),
      /^FAIL\t.*independent-audit/
    );
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('(10) P2: workflow discovery fails closed on pull_request_target, empty changed-files diff, unsupported globs, and release-gate skip overrides', () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-p2-'));
  try {
    assert.notEqual(
      runDiscovery({ GATE_ALLOWED_SKIP_WORKFLOW_JOBS: '.github/workflows/release-gate.yml#release-gate' }).status,
      0,
      'release-gate must never be allowlisted to skip'
    );
    assert.notEqual(
      runDiscovery({ GATE_ALLOWED_SKIP_WORKFLOW_JOBS: '.github/workflows/seo.yml#nonexistent-job' }).status,
      0,
      'Unknown job in GATE_ALLOWED_SKIP_WORKFLOW_JOBS must fail closed'
    );

    assert.notEqual(
      runDiscovery({ GATE_REQUIRE_CHANGED_FILES: '1', GATE_CHANGED_FILES_FILE: path.join(tmpDir, 'missing.txt') }).status,
      0
    );

    const emptyChanged = path.join(tmpDir, 'empty.txt');
    fs.writeFileSync(emptyChanged, '');
    assert.notEqual(
      runDiscovery({ GATE_REQUIRE_CHANGED_FILES: '1', GATE_CHANGED_FILES_FILE: emptyChanged }).status,
      0,
      'Empty changed-files list must fail closed'
    );

    const wfDir = path.join(tmpDir, 'workflows');
    fs.mkdirSync(wfDir, { recursive: true });
    fs.copyFileSync(path.join(root, '.github/workflows/release-gate.yml'), path.join(wfDir, 'release-gate.yml'));
    const validChanged = path.join(tmpDir, 'valid-changed.txt');
    fs.writeFileSync(validChanged, 'data/games-news.json\n');

    fs.writeFileSync(
      path.join(wfDir, 'pr-target.yml'),
      [
        'name: PR target',
        'on: [pull_request_target]',
        'jobs:',
        '  t:',
        '    runs-on: ubuntu-latest',
        '    steps: [{ run: echo hi }]'
      ].join('\n')
    );
    assert.notEqual(runDiscovery({ GATE_WF_DIR: wfDir, GATE_CHANGED_FILES_FILE: validChanged }).status, 0);
    fs.unlinkSync(path.join(wfDir, 'pr-target.yml'));

    fs.writeFileSync(
      path.join(wfDir, 'charclass.yml'),
      [
        'name: Character class filter',
        'on:',
        '  pull_request:',
        '    branches:',
        '      - "release-[0-9]*"',
        'jobs:',
        '  c:',
        '    runs-on: ubuntu-latest',
        '    steps: [{ run: echo hi }]'
      ].join('\n')
    );
    assert.notEqual(runDiscovery({ GATE_WF_DIR: wfDir, GATE_CHANGED_FILES_FILE: validChanged }).status, 0);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('discovery refuses unsupported quantifiers and preserves ordered and recursive path filters', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gtd-filter-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const wfDir = path.join(dir, 'workflows');
  fs.mkdirSync(wfDir);
  fs.copyFileSync(path.join(root, '.github/workflows/release-gate.yml'), path.join(wfDir, 'release-gate.yml'));
  const changed = path.join(dir, 'changed.txt');
  const workflow = path.join(wfDir, 'data-contract.yml');
  const writeFilter = (key, patterns) => fs.writeFileSync(workflow, [
    'on:',
    '  pull_request:',
    `    ${key}:`,
    ...patterns.map(pattern => `      - ${JSON.stringify(pattern)}`),
    'jobs:',
    '  check-data:',
    '    runs-on: ubuntu-latest',
    '    steps:',
    '      - run: echo ok'
  ].join('\n'));
  for (const mode of ['0', '1']) {
    const discover = files => {
      fs.writeFileSync(changed, files.join('\n') + '\n');
      return runDiscovery({ GATE_WF_DIR: wfDir, GATE_CHANGED_FILES_FILE: changed, GATE_FORCE_STDLIB_YAML: mode });
    };
    const included = files => {
      const result = discover(files);
      assert.equal(result.status, 0, result.stderr);
      return JSON.parse(result.stdout).workflows.some(w => w.path.endsWith('/data-contract.yml'));
    };
    for (const [pattern, operator, files] of [
      ['*.jsx?', '?', ['file.js', 'file.jsx', 'file.jsxx']],
      ['file+.js', '+', ['file.js', 'filee.js', 'file+.js']]
    ]) {
      writeFilter('paths', [pattern]);
      for (const file of files) {
        const result = discover([file]);
        assert.notEqual(result.status, 0, `mode ${mode}: do not silently interpret ${pattern}`);
        assert.ok(result.stderr.includes(`unsupported glob metacharacter '${operator}'`));
      }
    }
    writeFilter('paths', ['docs/**/*.md', '!docs/private/**', 'docs/private/README.md']);
    for (const file of ['docs/README.md', 'docs/a/README.md', 'docs/a/b/README.md', 'docs/private/README.md']) {
      assert.equal(included([file]), true, file);
    }
    assert.equal(included(['docs/private/a.md']), false);
    writeFilter('paths-ignore', ['docs/**/*.md']);
    assert.equal(included(['docs/a/b/README.md']), false);
    assert.equal(included(['docs/a/README.md', 'data/releases.json']), true);
  }
});
