import test from 'node:test';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { copyFileSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';

test('legacy task cannot overwrite another task or terminate a process by name', () => {
  const file = readFileSync(new URL('../ops/trial/desktop.ps1', import.meta.url), 'utf8');
  assert.doesNotMatch(file, /[^\x00-\x7f]|Stop-Process|Start-Process|taskkill|-Force\b|-Password\b|--insecure|--location|New-ScheduledTaskTrigger/i);
  assert.match(file, /-LogonType Interactive -RunLevel Limited/);
  assert.match(file, /--noproxy '\*' --resolve/);
});

test('protected return trace contains diagnostics, not private exception text', () => {
  const dir = mkdtempSync(join(tmpdir(), 'trial-log-'));
  try {
    copyFileSync(new URL('../ops/trial/kit.ps1', import.meta.url), join(dir, 'kit.ps1'));
    const run = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command', `
      $ErrorActionPreference='Stop'
      Set-StrictMode -Version Latest
      . ./kit.ps1
      $deny=$false; $protected=0
      function Assert-PrivatePath($Path) { if ($deny -and $Path.EndsWith('return.log')) { throw 'PRIVATE' } }
      function Protect-TrialFile($Path) { $script:protected++ }
      try { throw 'PRIVATE' } catch { Write-TrialDiagnostic 'task-start' $_ }
      Write-TrialDiagnostic 'verified'
      $deny=$true
      Write-TrialDiagnostic 'task-start'
      if ($protected -ne 1) { throw 'Wrong ACL count' }
    `], { cwd: dir, encoding: 'utf8', timeout: 10000 });
    assert.ifError(run.error);
    assert.equal(run.status, 0, run.stderr + run.stdout);
    const lines = readFileSync(join(dir, 'return.log'), 'ascii').trim().split(/\r?\n/);
    assert.equal(lines.length, 2);
    assert.match(lines[0], /^\S+ task-start line=\d+ hr=-?\d+$/);
    assert.match(lines[1], /^\S+ verified line=0 hr=0$/);
    assert.doesNotMatch(lines.join('') + run.stdout + run.stderr, /PRIVATE/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('offline desktop recovery, process identity, scheduler, queues and no user', () => {
  const run = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/trial-desktop.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 20000,
  });
  assert.ifError(run.error);
  assert.equal(run.status, 0, run.stderr + run.stdout);
  assert.equal(run.stdout.trim(), 'Desktop probes passed');
});
