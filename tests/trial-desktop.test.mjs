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

test('the hosted scheduler readback drives viewer and cashier recovery to done without launching a task', () => {
  const read = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8').replaceAll('\r\n', '\n');
  const harness = read('ops/msi/trial-lab.ps1');
  assert.match(harness, /Get-OwnedLaunch \$probe[\s\S]+0x41303[\s\S]+trial-desktop\.ps1" -Readback \$entry -Info \$info -Account \$account[\s\S]+Unregister-ScheduledTask/);
  const testSource = read('tests/trial-desktop.ps1');
  assert.match(testSource, /Invoke-TrialReturn -Timer[\s\S]+?\$marks\['done'\]/);
  assert.match(testSource, /Simulated cashier and viewer: one request, verified twice, done/);
});

function replayTask({ rid = 1234, user = 'operator', result = 0x41303, level = 'Limited' } = {}) {
  const run = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command', String.raw`
    $ErrorActionPreference='Stop'
    $account=@{Sid='S-1-5-21-9-8-7-${rid}';Account='VM\operator'}
    $readback=@{
      Principal=@{UserId='${user}';LogonType='Interactive';RunLevel='${level}'}
      Actions=@(@{Execute='C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
        Arguments=$null;WorkingDirectory='C:\Program Files\GourmelyPrint Bridge'})
      Triggers=$null;State='Ready'
    }
    $info=@{LastTaskResult=${result};LastRunTime=[datetime]'1999-11-30'}
    $before=ConvertTo-Json @($account,$readback,$info) -Depth 5
    & ./tests/trial-desktop.ps1 -Readback $readback -Info $info -Account $account
    if ($before -cne (ConvertTo-Json @($account,$readback,$info) -Depth 5)) { throw 'Changed scheduler input' }
  `], { cwd: new URL('../', import.meta.url), timeout: 15000, encoding: 'utf8' });
  assert.ifError(run.error);
  return run;
}

test('Windows task readback: an observed bare user is accepted, prior task execution is not', () => {
  const ready = replayTask();
  assert.equal(ready.status, 0, ready.stderr);
  assert.match(ready.stdout, /Simulated cashier and viewer: one request, verified twice, done/);
  const ran = replayTask({ result: 0 });
  assert.notEqual(ran.status, 0);
  assert.match(ran.stderr, /Trial desktop return could not be verified/);
});

for (const [rid, user] of [[500, 'operator'], [501, 'VM\\operator'], [500, 'S-1-5-21-9-8-7-500']]) {
  test('the runner is not the simulated cashier: ' + user, () => {
    const run = replayTask({ rid, user });
    assert.equal(run.status, 0, run.stdout + run.stderr);
    assert.match(run.stdout, /Runner SID eligible as cashier \(mock token\): False/);
    assert.match(run.stdout, /Simulated cashier and viewer: one request, verified twice, done/);
    assert.doesNotMatch(run.stdout + run.stderr, /operator|S-1-5-/i);
  });
}

test('the replay rejects an unrelated identity and preserves the scheduler privilege check', () => {
  const foreign = replayTask({ user: 'OTHER\\operator' });
  assert.notEqual(foreign.status, 0);
  assert.match(foreign.stderr, /Unrecognized scheduler identity/);
  const elevated = replayTask({ level: 'Highest' });
  assert.notEqual(elevated.status, 0);
  assert.match(elevated.stderr, /Trial desktop return could not be verified/);
});
