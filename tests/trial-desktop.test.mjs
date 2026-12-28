import test from 'node:test';
import { strict as assert } from 'node:assert';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

test('legacy task cannot overwrite another task or terminate a process by name', () => {
  const file = readFileSync(new URL('../ops/trial/desktop.ps1', import.meta.url), 'utf8');
  assert.doesNotMatch(file, /[^\x00-\x7f]|Stop-Process|Start-Process|taskkill|-Force\b|-Password\b|--insecure|--location|New-ScheduledTaskTrigger/i);
  assert.match(file, /-LogonType Interactive -RunLevel Limited/);
  assert.match(file, /--noproxy '\*' --resolve/);
});

test('offline desktop recovery, process identity, scheduler, queues and no user', () => {
  const run = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/trial-desktop.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 20000,
  });
  assert.ifError(run.error);
  assert.equal(run.status, 0, run.stderr + run.stdout);
  assert.equal(run.stdout.trim(), 'Desktop probes passed');
});
