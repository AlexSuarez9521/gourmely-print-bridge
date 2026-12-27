import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';

test('rehearsal builds both revisions on an ephemeral runner with read-only checkout', () => {
  const workflow = readFileSync(new URL('../.github/workflows/service-lab.yml', import.meta.url), 'utf8');
  assert.match(workflow, /branches: \[feat\/m649-service-020\]/);
  assert.match(workflow, /permissions:\s+contents: read\s+jobs:/);
  assert.match(workflow, /runs-on: windows-latest/);
  assert.match(workflow, /75b4cb1270b13888224152e144671a5d64987a14/);
  assert.equal(workflow.match(/persist-credentials: false/g)?.length, 2);
  assert.doesNotMatch(workflow, /secrets|upload-artifact|self-hosted|workflow_dispatch/i);
});

test('runner guard and automatic rollback, including interrupted transitions', () => {
  const run = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/lab-handover.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 20000,
  });
  assert.ifError(run.error);
  assert.equal(run.status, 0, run.stderr + run.stdout);
  assert.match(run.stdout, /handover probes passed/);
});
