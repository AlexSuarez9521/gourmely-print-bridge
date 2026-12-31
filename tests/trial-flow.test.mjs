import { test } from 'node:test';
import { strict as assert } from 'node:assert';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

test('an open status window cannot block the return, and no other deferred result passes', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-File', 'tests/trial-msi.ps1'], { cwd: new URL('..', import.meta.url), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr + result.stdout);
  assert.match(result.stdout, /Trial MSI outcomes passed/);
});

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
  const action = String.raw`$arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSScriptRoot + '\return.ps1" -Timer -KitHash ' + $KitHash.ToUpperInvariant()`;
  assert.ok(clock.includes(action));
  for (const file of ['channel', 'desktop', 'history']) {
    assert.doesNotMatch(read(file), /ExecutionPolicy|Bypass/i);
  }
  for (const file of ['trial','return','clock','flow','kit','stage']) {
    const body = file === 'clock' ? clock.replace(action, '') : read(file);
    assert.doesNotMatch(body, /[^\x00-\x7f]|ExecutionPolicy|Bypass|Restart-Computer|Invoke-WebRequest|https?:|localSecret|stationToken/i);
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
  assert.ok(hosted.includes(`'@PRUEBA - NO PREPARAR 1' + ("\`n"*8)`));
  const lab = read('ops/msi/lab.ps1');
  assert.ok(hosted.includes("refs/heads/lab/m649-combined"));
  assert.ok(!hosted.includes("refs/heads/lab/m649-trial"));
  const kit = read('ops/trial/kit.ps1');
  const names = kit.match(/^ +\$files = @\((.*)\)$/m)?.[1];
  assert.ok(names);
  for (const item of [hosted, read('ops/trial/stage.ps1')]) assert.ok(item.includes('$files = @(' + names + ')'));
  const launch = lab.indexOf('trial-lab.ps1');
  assert.ok(launch > lab.indexOf("Healthy '0.1.9' $true") && launch < lab.indexOf('$after = (Get-FileHash'));
  const guard = lab.indexOf('Assert-LabRunner');
  assert.ok(guard > 0 && guard < lab.indexOf('Set-ExecutionPolicy'));
  assert.match(lab, /\$env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or \$env:GITHUB_REF -cnotin @\('refs\/heads\/lab\/m649-combined', 'refs\/heads\/lab\/m649-scripts', 'refs\/heads\/main'\)/);
  assert.match(lab, /\$env:PSExecutionPolicyPreference = \$null[\s\S]+-NoProfile -NonInteractive @args[\s\S]+finally \{\s+\$env:PSExecutionPolicyPreference = \$inherited/);
  for (const scope of ['Process', 'MachinePolicy', 'UserPolicy', 'CurrentUser']) {
    assert.ok(lab.includes(`(Get-ExecutionPolicy -Scope ${scope}) -ne ''Undefined''`));
  }
  assert.doesNotMatch(lab, /Set-ExecutionPolicy (?!-Scope LocalMachine )/i);
  assert.match(lab, /Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy Restricted[\s\S]+Get-ExecutionPolicy\) -ne ''Restricted''[\s\S]+-ExecutionPolicy RemoteSigned -File "\$PSScriptRoot\/trial-lab.ps1"[\s\S]+finally \{\s+Invoke-LabWindowsShell -Command "Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy \$prior/);
  assert.doesNotMatch(lab, /-ExecutionPolicy Bypass/i);
  assert.ok(hosted.indexOf('github-hosted') > 0 && hosted.indexOf('github-hosted') < hosted.indexOf('Add-Printer'));
  assert.match(hosted, /-PrinterHostAddress 127\.0\.0\.1/);
  assert.match(hosted, /Send-TrialPaper -Number 1/);
  assert.doesNotMatch(hosted, /-Number 2|Stop-Process|Restart-Computer|ExecutionPolicy/);
  assert.match(hosted, /machine-restored/);
  assert.match(hosted, /-Step Install/);
});

test('the old job and the blocked CAJA probe survive the offline return in the disposable VM', () => {
  const read = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8').replace(/\r\n/g, '\n');
  const host = read('ops/msi/trial-lab.ps1');
  assert.match(host, /-MethodName Pause/);
  assert.match(host, /Add-HeldFixture 'M649-Old2'[\s\S]+Assert-HeldFixture \$old2/);
  assert.match(host, /New-TrialDesktopTask[\s\S]*Get-OwnedLaunch[\s\S]*0x41303[\s\S]*Unregister-ScheduledTask/);
  assert.doesNotMatch(host, /Start-ScheduledTask|Request-TrialDesktop/);
  assert.match(host, /Assert-PrivatePath \$trace[\s\S]+machine line=0 hr=0/);
  assert.match(host, /Add-HeldFixture 'M649-Old'[\s\S]*Save-TrialPlan[\s\S]*Start-ReturnClock[\s\S]*Invoke-TrialMsi install/);
  assert.match(host, /Send-TrialPaper -Number 1[\s\S]*Add-HeldFixture 'CAJA'[\s\S]*machine-restored[\s\S]*paper1-unconfirmed/);
  assert.match(host, /Assert-HeldFixture \$old[\s\S]*Assert-HeldFixture \$blocked/);
  const flow = read('ops/trial/flow.ps1');
  assert.match(flow, /WaitForExit\(8000\)/);
  assert.doesNotMatch(flow.slice(flow.indexOf('function Invoke-TrialReturn')), /Assert-LegacyIdle/);
  assert.doesNotMatch(host + flow + read('ops/trial/desktop.ps1'), /(?:Remove|Restart|Resume|Suspend)-PrintJob|Clear-Printer/i);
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

test('staging and plan bind the owner and check it before publishing', () => {
  const read = file => readFileSync(new URL('../ops/trial/' + file + '.ps1',import.meta.url),'utf8').replace(/\r\n/g,'\n');
  const stage = read('stage');
  const kit = read('kit');
  const afterHash = stage.slice(stage.indexOf("throw 'Untrusted kit."), stage.indexOf('[IO.Directory]::Move'));
  assert.match(afterHash, /\$files \+ @\('inventory\.sha256'\)[\s\S]+Protect-TrialFile[\s\S]+Assert-TrialInventory/);
  assert.match(kit, /Protect-TrialFile \(Join-Path \$PSScriptRoot 'plan\.tmp'\)\s+\[IO.File\]::Move/);
  assert.match(kit, /O:BAD:P\(A;;FA;;;SY\)\(A;;FA;;;BA\)/);
  const r = spawnSync('pwsh', ['-NoProfile','-NonInteractive','-File','tests/trial-permissions.ps1'], {
    cwd: new URL('../', import.meta.url), timeout: 10000, encoding: 'utf8',
  });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /Verified owner readback/);
});

test('hosted kit identifies the exact scripts used without publishing the fixture', () => {
  const attrs = readFileSync(new URL('../.gitattributes',import.meta.url),'utf8');
  assert.match(attrs, /^ops\/trial\/\*\.ps1 text eol=lf\r?$/m);
  const host = readFileSync(new URL('../ops/msi/trial-lab.ps1',import.meta.url),'utf8');
  assert.match(host, /if \(\$file -like '\*\.ps1'\) \{ Write-Host "Kit SHA256 \$file \$hash" \}/);
});
