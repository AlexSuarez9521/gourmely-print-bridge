import { test } from 'node:test';
import { strict as assert } from 'node:assert';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

test('the local return is armed before cutover and can recover without a desktop or network', () => {
  const result = spawnSync('pwsh', ['-NonInteractive', '-NoProfile', '-File', 'tests/trial-flow.ps1'], {
    cwd: new URL('../', import.meta.url), timeout: 20000, encoding: 'utf8',
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /Trial flow probes passed/);
});

test('fixed timer and operator entry points do not depend on credentials, network or reboot commands', () => {
  const read = name => readFileSync(new URL('../ops/trial/' + name + '.ps1', import.meta.url), 'utf8').replace(/\r\n/g, '\n');
  const clock = read('clock');
  assert.match(clock, /New-ScheduledTaskTrigger -AtStartup/);
  assert.match(clock, /-RepetitionInterval \(New-TimeSpan -Minutes 1\)/);
  assert.match(clock, /-StartWhenAvailable/);
  assert.match(clock, /-LogonType ServiceAccount/);
  assert.doesNotMatch(clock, /-Force\b|-RunOnlyIfNetworkAvailable/);
  assert.doesNotMatch(read('return') + clock, /Send-TrialPaper|Invoke-TrialStep/);
  for (const file of ['trial','return','clock','flow','kit','stage']) {
    assert.doesNotMatch(read(file), /[^\x00-\x7f]|ExecutionPolicy|Bypass|Restart-Computer|Invoke-WebRequest|https?:|localSecret|stationToken/i);
  }
});

test('timer verifies offline settings and a real acknowledgement before cutover, never removes a foreign task', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/trial-clock.ps1'], {
    cwd: new URL('../', import.meta.url), timeout: 10000, encoding: 'utf8',
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout, /Trial clock probes passed/);
});

test('the hosted rehearsal uses the same kit and verifies virtual output and an offline timer return before upload', () => {
  const read = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8').replace(/\r\n/g, '\n');
  const hosted = read('ops/msi/trial-lab.ps1');
  const lab = read('ops/msi/lab.ps1');
  const kit = read('ops/trial/kit.ps1');
  const names = kit.match(/^ +\$files = @\((.*)\)$/m)?.[1];
  assert.ok(names);
  for (const item of [hosted, read('ops/trial/stage.ps1')]) assert.ok(item.includes('$files = @(' + names + ')'));
  const launch = lab.indexOf('trial-lab.ps1');
  assert.ok(launch > lab.indexOf("Healthy '0.1.9' $true") && launch < lab.indexOf('$after = (Get-FileHash'));
  assert.ok(hosted.indexOf('github-hosted') > 0 && hosted.indexOf('github-hosted') < hosted.indexOf('Add-Printer'));
  assert.match(hosted, /-PrinterHostAddress 127\.0\.0\.1/);
  assert.match(hosted, /Send-TrialPaper -Number 1/);
  assert.doesNotMatch(hosted, /-Number 2|Stop-Process|Restart-Computer|ExecutionPolicy/);
  assert.match(hosted, /machine-restored/);
  assert.match(hosted, /-Step Install/);
});

for (const probe of ['client', 'recovery']) {
  test('timer guard: ' + probe, () => {
    const result = spawnSync('pwsh', ['-NonInteractive','-NoProfile','-File','tests/trial-guards.ps1',probe], {
      cwd: new URL('../', import.meta.url), timeout: 10000, encoding: 'utf8',
    });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, /Guard probes passed/);
  });
}

test('a failed digest cannot leave an executable kit at the live destination', () => {
  const src = readFileSync(new URL('../ops/trial/stage.ps1', import.meta.url), 'utf8').replace(/\r\n/g, '\n');
  const publish = src.indexOf('[IO.Directory]::Move($dst,$live)');
  assert.ok(src.indexOf('[guid]::NewGuid()') > 0);
  assert.ok(publish > src.indexOf("throw 'Untrusted kit."));
  assert.ok(publish > src.indexOf('inventory.sha256'));
  assert.ok(publish < src.indexOf('. "$live\\kit.ps1"'));
});
