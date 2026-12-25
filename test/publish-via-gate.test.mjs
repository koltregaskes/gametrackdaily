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

const REPO = 'koltregaskes/gametrackdaily';
const BRANCH = 'bot/publish-refresh-games-news';
const HEAD_SHA = 'b2e007909e8080366285ae251f8b6d9cbbaf5fd3';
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

  return ({ runs, checks, statuses = [] }) => {
    const expFile = path.join(tmpDir, 'expected.json');
    const runsFile = path.join(tmpDir, 'runs.json');
    const checksFile = path.join(tmpDir, 'checks.json');
    const statusesFile = path.join(tmpDir, 'statuses.json');
    fs.writeFileSync(expFile, JSON.stringify(expectedObj));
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

    // Baseline all-success passes
    assert.match(evalGate({ runs, checks }), /^PASS\t/);

    // Only job in an expected workflow ending skipped -> MUST FAIL
    const skippedJobChecks = checks.map(c => (c.name === 'validate' ? { ...c, conclusion: 'skipped' } : c));
    assert.match(evalGate({ runs, checks: skippedJobChecks }), /^FAIL\t.*validate.*skipped/i);

    // Only job in an expected workflow ending neutral -> MUST FAIL
    const neutralJobChecks = checks.map(c => (c.name === 'security' ? { ...c, conclusion: 'neutral' } : c));
    assert.match(evalGate({ runs, checks: neutralJobChecks }), /^FAIL\t.*security.*neutral/i);

    // Missing required job check-run (even when another extra check-run exists in that suite) -> MUST FAIL
    const wrongJobNameChecks = checks.map(c => (c.name === 'seo' ? { ...c, name: 'unexpected-helper' } : c));
    assert.match(evalGate({ runs, checks: wrongJobNameChecks }), /^FAIL\t.*seo/);

    // Explicitly named workflow job in GATE_ALLOWED_SKIP_WORKFLOW_JOBS may conclude skipped, but never neutral or failure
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

    // Failed external check-run outside workflow suites -> MUST FAIL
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

    // Still-running external check-run outside workflow suites -> MUST BE PENDING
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

    // Unallowlisted external check-run concluding skipped or neutral -> MUST FAIL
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

    // Explicitly named external check CodeRabbit (app.slug == coderabbitai) concluding skipped -> PASS; spoofed app or in_progress or failure -> rejected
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

    // Commit statuses on HEAD: failure/error -> FAIL, pending -> PENDING, superseded pending->success + 160 KB check summary -> PASS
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

test('(3) changed remote PR head is never adopted, behind updates use local rebase + force-with-lease, and pre-merge read fails closed', () => {
  const scriptText = readScript();
  assert.equal(scriptText.includes('EXPECTED_SHA="${CURRENT_SHA}"'), false, 'Must never adopt unverified CURRENT_SHA');
  assert.equal(scriptText.includes('EXPECTED_SHA="${HEAD_SHA}"'), false, 'Must never adopt unverified remote HEAD_SHA');
  assert.equal(scriptText.includes('pulls/${PR}/update-branch'), false, 'Must rebase locally rather than creating unverified remote update-branch commits');
  assert.equal(scriptText.includes('STATE="unknown"'), false, 'Pre-merge PR fetch failure must not fall through as STATE="unknown"');
  assert.equal(scriptText.includes('--argjson'), false);
  assert.equal(scriptText.includes('declare -A'), false);
  assert.match(scriptText, /--force-with-lease=/);
  assert.match(scriptText, /-f "sha=\$\{EXPECTED_SHA\}"/);
});

test('(4) workflow discovery fails closed on broken/unreadable files and evaluates path, branch, and type filters', () => {
  const scriptText = readScript();
  assert.equal(scriptText.includes('printf \'[".github/workflows/release-gate.yml"]\\n\''), false, 'Must not fail open to release-gate-only fallback');

  // Exact real repository inventory including required jobs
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

    // Path-filtered workflow: included when changed file matches, excluded when changed file does not match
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

    // Malformed YAML workflow -> MUST fail closed (non-zero exit), never silently omitted
    fs.writeFileSync(path.join(wfDir, 'malformed.yml'), 'on: [pull_request\njobs: :\n');
    const badYamlRes = runDiscovery({ GATE_WF_DIR: wfDir, GATE_CHANGED_FILES_FILE: changedMatch });
    assert.notEqual(badYamlRes.status, 0, 'Malformed YAML workflow must fail closed');
    const badYamlStdlib = runDiscovery({ GATE_WF_DIR: wfDir, GATE_CHANGED_FILES_FILE: changedMatch, GATE_FORCE_STDLIB_YAML: '1' });
    assert.notEqual(badYamlStdlib.status, 0, 'Malformed YAML workflow must fail closed without PyYAML');
    fs.unlinkSync(path.join(wfDir, 'malformed.yml'));

    // Undecodable / unreadable workflow -> MUST fail closed (non-zero exit)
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

  // Open PR targeting non-main base -> FAIL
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

  // Open draft PR -> FAIL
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

  // Valid open PR targeting main -> REUSE with number and current head SHA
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

  // Empty open PR list -> CREATE
  assert.equal(evalSelectPr([]), 'CREATE');

  // Approval selector verification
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

    // Foreign PR sharing same commit SHA is ignored (never approved)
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

    // Untrusted new workflow on our PR in action_required -> UNTRUSTED (aborts without approving)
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

    // Trusted expected workflow bound to exact PR, base=main, branch, repo, and SHA -> APPROVE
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
