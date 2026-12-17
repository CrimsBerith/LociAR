import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { checkPrerequisites, completedTests, emulatorEnvironment, preflight, releaseSteps, runSteps } from '../release-preflight.mjs';
import { deploy, deploymentEnvironment, functionDeploymentBatches, RESUME_FILE, RETIRED_FUNCTIONS, retiredFunctionsToDelete, savedResume, UNDEPLOYED_PAYMENT_FUNCTIONS } from '../firebase-deploy.mjs';

const NO_FUNCTIONS = JSON.stringify({ status: 'success', result: [] });
const ok = args => ({ status: 0, ...(args[0] === 'functions:list' ? { stdout: NO_FUNCTIONS } : {}) });

const completeNode = 'TAP version 13\n1..2\n# tests 2\n# pass 2\n# fail 0\n# cancelled 0\n# skipped 0\n# todo 0\n# duration_ms 2.5\n';

test('Linux Java 21 runs the required gates; missing or old Java fails closed', () => {
  assert.doesNotThrow(() => checkPrerequisites(() => ({ status: 0, stderr: 'openjdk version "21.0.8"' })));
  for (const result of [{ status: 0, stderr: 'openjdk version "17.0.1"' }, { status: 1, stderr: 'missing' }, { error: new Error('ENOENT') }]) {
    assert.throws(() => checkPrerequisites(() => result), /Java 21/);
  }
});

test('a security-rule failure preserves status and prevents all later gates and Firebase calls', () => {
  const called = [];
  const validate = () => runSteps(releaseSteps(), { onStep() {}, runner(command, args) {
    called.push([command, ...args]);
    return { status: args.includes('test:rules') ? 42 : 0, stdout: completeNode };
  } });
  assert.throws(() => deploy({ validate, runner() { throw new Error('Deployment must not run'); } }), error => error.exitCode === 42);
  assert.ok(called.at(-1).includes('test:rules'));
  assert.equal(called.some(args => args.includes('test:emulator')), false);
});

test('an audit failure prevents emulator acceptance and deployment', () => {
  const called = [];
  assert.throws(() => runSteps(releaseSteps(), { onStep() {}, runner(command, args) {
    called.push(args);
    return { status: args.includes('check-dependency-audit.mjs') || args.includes('scripts/check-dependency-audit.mjs') ? 7 : 0, stdout: completeNode };
  } }), error => error.exitCode === 7);
  assert.equal(called.some(args => args.includes('test:rules')), false);
});

test('isolated location-note acceptance is mandatory and incomplete evidence stops release', () => {
  const steps = releaseSteps();
  const index = steps.findIndex(step => step.args.includes('test:notes'));
  assert.ok(index > steps.findIndex(step => step.args.includes('test:emulator')));
  assert.equal(steps[index].testSummary, 'node');
  for (const result of [{ status: 17 }, { status: 0, stdout: '' }]) {
    const called = [];
    assert.throws(() => runSteps(steps, { onStep() {}, onOutput() {}, runner(command, args) {
      called.push(args);
      return args.includes('test:notes') ? result : { status: 0, stdout: completeNode };
    } }));
    assert.equal(called.at(-1).includes('test:notes'), true);
    assert.equal(called.some(args => args.includes('build:ci')), false);
  }
});

test('dry run validates but never selects live credentials or calls Firebase', () => {
  let checked = 0;
  deploy({ dryRun: true, env: { OIC_MANIFEST_PATH: '/must-not-read' }, validate() { checked++; }, runner() { throw new Error('Live call'); } });
  assert.equal(checked, 1);
});

test('plan mode does not even probe Java or execute tests', () => {
  assert.ok(preflight({ planOnly: true, runner() { throw new Error('No command may run'); } }).length > 0);
});

test('empty managed identity refuses platform bootstrap ADC, without reading the credential file', () => {
  const root = mkdtempSync(path.join(tmpdir(), 'loci-deploy-identity-'));
  try {
    const manifest = path.join(root, 'manifest.json');
    writeFileSync(manifest, JSON.stringify({ version: 1, connections: [] }));
    assert.throws(() => deploymentEnvironment({ OIC_MANIFEST_PATH: manifest, GOOGLE_APPLICATION_CREDENTIALS: '/must-not-read' }), /authorized managed GCP/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('Firebase project access failure prevents deploy and keeps its status', () => {
  const called = [];
  assert.throws(() => deploy({ env: {}, validate() {}, runner(command, args) { called.push(args); return { status: 13 }; } }), error => error.exitCode === 13);
  assert.deepEqual(called.map(args => args[0]), ['apps:list']);
});

test('successful deployment explicitly targets the fixed project and does not force resource deletion', () => {
  const called = [];
  deploy({ env: {}, validate() {}, runner(command, args) { called.push(args); return ok(args); } });
  const args = called[1];
  assert.equal(args[0], 'deploy');
  assert.equal(args[args.indexOf('--project') + 1], 'lociar-2f38c');
  assert.equal(args.includes('--force'), false);
  assert.equal(args.includes('--non-interactive'), true);
  assert.throws(() => deploymentEnvironment({ FIRESTORE_EMULATOR_HOST: '127.0.0.1:8080' }), /Emulator selectors/);
});

test('deployment visits every exported function exactly once in bounded sequential batches', () => {
  const calls = [];
  deploy({ env: {}, validate() {}, runner(command, args) { calls.push(args); return ok(args); } });
  const batches = functionDeploymentBatches();
  const targeted = calls.slice(2).filter(args => args[0] === 'deploy').map(args => args[args.indexOf('--only') + 1].split(',').map(name => name.slice('functions:'.length)));
  assert.deepEqual(targeted, batches);
  assert.ok(batches.length > 1);
  assert.ok(batches.every(batch => batch.length === 1));
  const names = batches.flat();
  assert.equal(new Set(names).size, names.length);
  for (const name of ['createPost', 'getGifConfig', 'onWorldMapFinalized', 'onDeletedAccountObjectFinalized']) assert.ok(names.includes(name));
  for (const size of [0, 11, 1.5]) assert.throws(() => functionDeploymentBatches(undefined, size));
});

test('a failed function batch is retried once, then stops subsequent batches and retains the deployment error status', () => {
  const calls = []; const waits = [];
  const first = functionDeploymentBatches()[0][0];
  assert.throws(() => deploy({ env: {}, validate() {}, sleep: s => waits.push(s), runner(command, args) {
    calls.push(args);
    return { status: args.includes('functions:' + first) ? 29 : 0 };
  } }), error => error.exitCode === 29 && error.message.includes('--resume-from=' + first));
  assert.equal(calls.length, 4);
  assert.deepEqual(waits, [30]);
});

test('a transient function failure succeeds on the retry and the deploy continues', () => {
  const calls = []; let failed = false;
  deploy({ env: {}, validate() {}, sleep() {}, runner(command, args) {
    calls.push(args);
    if (args[0] === 'deploy' && args.includes('functions:' + functionDeploymentBatches()[1][0]) && !failed) { failed = true; return { status: 1 }; }
    return ok(args);
  } });
  const deploys = calls.filter(args => args[0] === 'deploy').length;
  assert.equal(deploys, 1 + functionDeploymentBatches().length + 1);
});

test('the retry confirms a new failure policy with --force for that one function only', () => {
  const calls = [];
  const target = functionDeploymentBatches()[2][0];
  deploy({ env: {}, validate() {}, sleep() {}, runner(command, args) {
    calls.push(args);
    // The Firebase CLI refuses a newly retried function until --force confirms the policy.
    if (args.includes('functions:' + target) && !args.includes('--force')) return { status: 1 };
    return ok(args);
  } });
  const forced = calls.filter(args => args.includes('--force'));
  assert.equal(forced.length, 1);
  assert.deepEqual(forced[0].slice(0, 3), ['deploy', '--only', 'functions:' + target]);
  assert.equal(calls.filter(args => args[0] === 'deploy' && !args.includes('functions:' + target)).every(args => !args.includes('--force')), true);
});

test('resume skips rules and earlier functions but still runs the local checks', () => {
  const calls = []; let checked = 0;
  const batches = functionDeploymentBatches();
  const from = batches[5][0];
  deploy({ env: {}, resumeFrom: from, validate() { checked++; }, runner(command, args) { calls.push(args); return ok(args); } });
  assert.equal(checked, 1);
  const deploys = calls.filter(args => args[0] === 'deploy').map(args => args[args.indexOf('--only') + 1]);
  assert.equal(deploys.includes('firestore,storage'), false);
  assert.deepEqual(deploys, batches.slice(5).map(batch => batch.map(name => 'functions:' + name).join(',')));
  assert.throws(() => deploy({ env: {}, resumeFrom: 'noSuchFunction', validate() { throw new Error('must not validate'); }, runner() { throw new Error('must not run'); } }), /Unknown function/);
});

test('complete Node and Playwright summaries accept every passing test, with terminal colors', () => {
  assert.equal(completedTests(completeNode, 'node'), 2);
  assert.equal(completedTests(completeNode.replaceAll('\n', '\r\n'), 'node'), 2);
  assert.equal(completedTests('\u001b[32mRunning 8 tests using 2 workers\u001b[0m\n  8 passed (3.1s)\n', 'playwright'), 8);
});

test('missing, zero-test, truncated and ambiguous Node summaries cannot approve a release', () => {
  for (const output of [undefined, '', 'TAP version 13\nok 1 - first test\n',
    completeNode.replace('# duration_ms 2.5\n', ''),
    completeNode.replaceAll('2\n', '0\n'),
    completeNode + '# tests 2\n',
    completeNode.replace('# tests 2', '# tests 9007199254740992')]) {
    assert.throws(() => completedTests(output, 'node'));
  }
});

test('failed, skipped, cancelled and todo tests fail even when the command returns success', () => {
  for (const key of ['fail', 'skipped', 'cancelled', 'todo']) {
    const output = completeNode.replace(`# ${key} 0`, `# ${key} 1`);
    assert.throws(() => completedTests(output, 'node'));
  }
  assert.throws(() => completedTests(completeNode.replace('# pass 2', '# pass 1'), 'node'));
});

test('incomplete or interrupted Playwright runs cannot approve a release', () => {
  for (const output of ['', 'Running 8 tests using 2 workers\n',
    'Running 0 tests using 1 worker\n  0 passed\n',
    'Running 8 tests using 2 workers\n  6 passed\n  2 interrupted\n',
    'Running 8 tests using 2 workers\n  8 passed\n  1 skipped\n',
    'Running 8 tests using 2 workers\n  8 passed\n  8 passed\n']) {
    assert.throws(() => completedTests(output, 'playwright'));
  }
});

test('a zero-exit emulator shutdown with an incomplete child stops later checks and deployment', () => {
  const called = [];
  const steps = [
    { label: 'Emulator', command: 'firebase', args: [], testSummary: 'node' },
    { label: 'Later gate', command: 'must-not-run', args: [] },
  ];
  assert.throws(() => deploy({ dryRun: true, validate() {
    runSteps(steps, { onStep() {}, onOutput() {}, runner(command) {
      called.push(command);
      return { status: 0, stdout: 'TAP version 13\nok 1 - first test\n' };
    } });
  }, runner() { throw new Error('Deployment must not run'); } }), /incomplete test evidence/);
  assert.deepEqual(called, ['firebase']);
});

test('complete child evidence permits the next gate and keeps its output visible', () => {
  const called = [];
  const output = [];
  runSteps([
    { label: 'Tests', command: 'node', args: [], testSummary: 'node' },
    { label: 'Later gate', command: 'next', args: [] },
  ], { onStep() {}, onOutput: value => output.push(value), runner(command, args, options) {
    called.push(command);
    if (command === 'node') {
      assert.deepEqual(options.stdio, ['inherit', 'pipe', 'pipe']);
      return { status: 0, stdout: completeNode, stderr: 'child warning\n' };
    }
    assert.equal(options.stdio, 'inherit');
    return { status: 0 };
  } });
  assert.deepEqual(called, ['node', 'next']);
  assert.deepEqual(output, [completeNode, 'child warning\n']);
});

test('retired functions are deleted by name, last, and only while they are still deployed', () => {
  const calls = [];
  const listed = JSON.stringify({ status: 'success', result: [
    { id: 'retryAccountDeletions', region: 'us-central1' }, { id: 'cleanupPostMedia', region: 'us-central1' },
    { id: 'reconcileNoteDensity', region: 'europe-west1' }, { id: 'createPost', region: 'us-central1' },
  ] });
  deploy({ env: {}, validate() {}, runner(command, args) {
    calls.push(args);
    return { status: 0, ...(args[0] === 'functions:list' ? { stdout: listed } : {}) };
  } });
  const last = calls.at(-1);
  assert.deepEqual(last, ['functions:delete', 'retryAccountDeletions', 'cleanupPostMedia', '--region', 'us-central1', '--project', 'lociar-2f38c', '--force', '--non-interactive']);
  assert.equal(calls.at(-2)[0], 'functions:list');
  assert.ok(calls.slice(0, -2).every(args => args[0] !== 'functions:delete'), 'nothing is deleted before every current function is deployed');

  const quiet = [];
  deploy({ env: {}, validate() {}, runner(command, args) { quiet.push(args); return ok(args); } });
  assert.equal(quiet.some(args => args[0] === 'functions:delete'), false, 'a rerun deletes nothing');

  assert.throws(() => retiredFunctionsToDelete('not json'), /no function inventory/);
  assert.deepEqual(retiredFunctionsToDelete(listed, RETIRED_FUNCTIONS, ['cleanupPostMedia']), ['retryAccountDeletions'],
    'a name exported again is live code');
  const exported = functionDeploymentBatches().flat();
  assert.deepEqual(RETIRED_FUNCTIONS.filter(name => exported.includes(name)), [], 'retired names are not exported');
});

test('a busy 8080 moves only the Firestore emulator into a throwaway config', () => {
  const root = mkdtempSync(path.join(tmpdir(), 'preflight-'));
  try {
    writeFileSync(path.join(root, 'firebase.json'), JSON.stringify({ firestore: { rules: 'firestore.rules' }, emulators: { firestore: { host: '127.0.0.1', port: 8080 }, auth: { port: 9099 } } }));
    const free = emulatorEnvironment({ A: '1' }, root, { busy: () => false });
    assert.deepEqual(free, { A: '1' });
    const moved = emulatorEnvironment({}, root, { busy: port => port === 8080 });
    assert.equal(moved.LOCIAR_FIREBASE_CONFIG, path.join(root, '.firebase.preflight.json'));
    const written = JSON.parse(readFileSync(moved.LOCIAR_FIREBASE_CONFIG, 'utf8'));
    assert.equal(written.emulators.firestore.port, 8280);
    assert.equal(written.emulators.auth.port, 9099);
    assert.equal(written.firestore.rules, 'firestore.rules');
    assert.equal(emulatorEnvironment({ LOCIAR_FIRESTORE_EMULATOR_PORT: '9180' }, root, { busy: port => port === 8080 }).LOCIAR_FIREBASE_CONFIG, moved.LOCIAR_FIREBASE_CONFIG);
    assert.equal(JSON.parse(readFileSync(moved.LOCIAR_FIREBASE_CONFIG, 'utf8')).emulators.firestore.port, 9180);
    assert.throws(() => emulatorEnvironment({}, root, { busy: () => true }), /both in use/);
    assert.throws(() => emulatorEnvironment({ LOCIAR_FIRESTORE_EMULATOR_PORT: '80' }, root, { busy: port => port === 8080 }), /Invalid/);
    assert.deepEqual(emulatorEnvironment({ LOCIAR_FIREBASE_CONFIG: '/x.json' }, root, { busy: () => true }), { LOCIAR_FIREBASE_CONFIG: '/x.json' });
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('a failed retry leaves a resume marker for the same commit only', () => {
  const root = mkdtempSync(path.join(tmpdir(), 'deploy-resume-'));
  try {
    const target = functionDeploymentBatches()[3][0];
    assert.throws(() => deploy({ env: {}, validate() {}, sleep() {}, runner(command, args) {
      return args.includes('functions:' + target) ? { status: 5 } : ok(args);
    } }), new RegExp('continues from ' + target));
    writeFileSync(path.join(root, RESUME_FILE), JSON.stringify({ head: 'abc', function: target }));
    assert.equal(savedResume(root, 'abc'), target);
    assert.equal(savedResume(root, 'def'), undefined);
    writeFileSync(path.join(root, RESUME_FILE), 'not json');
    assert.equal(savedResume(root, 'abc'), undefined);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test('payment functions stay off: never deployed, and removed when a deploy finds them live', () => {
  const names = functionDeploymentBatches().flat();
  for (const name of UNDEPLOYED_PAYMENT_FUNCTIONS) assert.equal(names.includes(name), false, name + ' must not be deployed');
  for (const name of ['supportStripeWebhook', 'supportCheckoutReturn', 'createPost']) assert.ok(names.includes(name));
  const source = readFileSync(new URL('../../functions/src/index.ts', import.meta.url), 'utf8');
  for (const name of UNDEPLOYED_PAYMENT_FUNCTIONS) assert.ok(source.includes(name), name + ' is still exported for the explicit payment deploy');
  const live = JSON.stringify({ result: [
    { id: 'readSupportCatalog', region: 'us-central1' }, { id: 'supportCryptoWebhook', region: 'us-central1' },
    { id: 'createPost', region: 'us-central1' }, { id: 'searchGifs', region: 'us-central1' }] });
  const calls = [];
  deploy({ env: {}, validate() {}, runner(command, args) {
    calls.push(args);
    return args[0] === 'functions:list' ? { status: 0, stdout: live } : ok(args);
  } });
  const removal = calls.find(args => args[0] === 'functions:delete');
  assert.deepEqual(removal.slice(1, removal.indexOf('--region')).sort(), ['readSupportCatalog', 'searchGifs', 'supportCryptoWebhook']);
});
