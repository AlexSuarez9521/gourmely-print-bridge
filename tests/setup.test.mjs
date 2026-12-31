import test from 'node:test';
import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { appendFileSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { files, pack } from '../ops/setup/pack.mjs';

const cwd = new URL('../', import.meta.url);
const read = path => readFileSync(new URL(path, cwd), 'utf8').replaceAll('\r\n', '\n');
const pwsh = (...args) => spawnSync('pwsh', ['-NoProfile', '-NonInteractive', ...args], { cwd, encoding: 'utf8', timeout: 60000 });

test('a power cut at any step ends with exactly one program that prints', () => {
  const run = pwsh('-File', 'tests/setup-flow.ps1');
  assert.equal(run.status, 0, run.stdout + run.stderr);
  const [, cuts, double, back] = run.stdout.match(/Setup flow passed; (\d+) power cuts, (\d+) double cuts, (\d+) cuts going back/) ?? [];
  assert.ok(cuts >= 400 && double >= 850 && back >= 70, run.stdout);
});

test('every script parses, and Windows PowerShell 5.1 reads its accents', () => {
  for (const name of ['aviso', 'flow', 'machine', 'setup']) {
    const raw = readFileSync(new URL(`ops/setup/${name}.ps1`, cwd));
    const accents = raw.some(byte => byte > 127);
    assert.equal(accents, raw[0] === 0xef && raw[1] === 0xbb && raw[2] === 0xbf, `${name}: byte order mark`);
    // Syntax of PowerShell 7 that 5.1 does not have.
    assert.doesNotMatch(raw.toString('utf8').replace(/#.*$/gm, ''), /\?\?|\?\.|&&|\|\||-Parallel|utf8NoBOM/);
  }
  const run = pwsh('-Command', "foreach ($f in Get-ChildItem ops/setup/*.ps1) { $e=$null; [void][Management.Automation.Language.Parser]::ParseFile($f.FullName,[ref]$null,[ref]$e); if ($e.Count) { throw $f.Name } }");
  assert.equal(run.status, 0, run.stderr);
});

test('the installer does not depend on who starts it, and checks every command before any change', () => {
  // Nothing but built-in commands may come before the module folders are set.
  const setup = read('ops/setup/setup.ps1');
  assert.match(setup, /Set-StrictMode -Version 2\.0\n#[^\n]*\nif \(\$env:SystemRoot\) { \$env:PSModulePath = /);
  const before = setup.split('. "$PSScriptRoot\\machine.ps1"')[0].replace(/^\s*#.*$/gm, '');
  assert.deepEqual([...new Set(before.match(/\b(?:Get|Set|New|Test|Join|Split|Convert\w*|Copy|Remove|Start|Write|Assert)-\w+/g))].sort(), ['Set-StrictMode', 'Start-Process', 'Write-Host']);
  for (const name of ['setup', 'machine', 'aviso']) assert.match(read(`ops/setup/${name}.ps1`), /\$env:PSModulePath = "\$env:SystemRoot\\System32\\WindowsPowerShell/, name);
  assert.match(setup, /machine\.ps1"\nif \(!\$Resume -and !\$GoBack\) { Assert-Commands }\n/);
  // The list is what the scripts really call, no more and no less.
  const run = pwsh('-Command', `
    $used = @{}; $own = @{}
    foreach ($file in 'ops/setup/setup.ps1','ops/setup/flow.ps1','ops/setup/machine.ps1','ops/setup/aviso.ps1','ops/trial/history.ps1') {
      $tree = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path $file), [ref]$null, [ref]$null)
      foreach ($node in $tree.FindAll({ $true }, $true)) {
        if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) { $own[$node.Name] = 1 }
        if ($node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName()) { $used[$node.GetCommandName()] = 1 }
      }
    }
    . ./ops/setup/machine.ps1
    $used['C:\\Windows\\System32\\msiexec.exe'] = 1; $used.Remove('Get-Command')
    $difference = Compare-Object @($used.Keys | Where-Object { !$own[$_] } | Sort-Object) @($Commands | Sort-Object)
    if ($difference) { throw ($difference | Out-String) }
    function Get-Command($Name) { if ($Name -ne 'Get-Printer') { $true } }
    try { Assert-Commands } catch { if ($_.Exception.Message -like '*Get-Printer*No se*') { exit 0 } }
    throw 'a missing command was accepted'`);
  assert.equal(run.status, 0, run.stderr);
});

test('a changed or missing file stops the installer', () => {
  const dir = mkdtempSync(join(tmpdir(), 'kit-'));
  writeFileSync(join(dir, 'fake.msi'), 'not a package');
  const kit = join(dir, 'kit');
  assert.equal(pack(join(dir, 'fake.msi'), kit).length, files.length);
  const check = () => pwsh('-Command', `. ./ops/setup/machine.ps1; Assert-Kit '${kit}'`);
  assert.equal(check().status, 0, check().stderr);
  appendFileSync(join(kit, 'flow.ps1'), ' ');
  const changed = check();
  assert.notEqual(changed.status, 0);
  assert.match(changed.stderr, /incompletos o cambiaron/);
  assert.match(read('ops/setup/machine.ps1'), new RegExp(files.map(f => `'${f.replace('.', '\\.')}'`).join(', ')));
});

test('the installer has no timed return, no network download, no force and no secret', () => {
  const all = ['flow', 'machine', 'setup', 'aviso'].map(n => read(`ops/setup/${n}.ps1`)).join('\n');
  assert.doesNotMatch(all, /Restart-Computer|Stop-Computer|Invoke-WebRequest|DownloadFile|taskkill|Set-ExecutionPolicy|localSecret/);
  // The token is only tested for presence, never copied to a variable or a log.
  assert.deepEqual(all.match(/stationToken/g).length, 2);
  // The minute-long repetition only exists until the state is final.
  const flow = read('ops/setup/flow.ps1');
  assert.match(flow, /Set-Phase \$State 'done' }[^}]+Remove-Rollback \$State }[^}]+Remove-OtherRegistration \$State }[^}]+Remove-OldStart }\s+Set-Notice 'listo'\s+Complete-Task \$State/);
  assert.match(flow, /Set-Phase \$State 'returned' }\s+Set-Notice 'regreso'\s+Complete-Task \$State/);
});

test('an interrupted installation is told apart from one that is alive', () => {
  const run = pwsh('-Command', `. ./ops/setup/machine.ps1
    foreach ($case in @(@($true,$false,$false,'busy'), @($true,$true,$true,'busy'), @($false,$true,$false,'busy'),
                        @($false,$false,$true,'suspended'), @($false,$false,$false,'idle'))) {
      if ((Resolve-InstallerState $case[0] $case[1] $case[2]) -ne $case[3]) { throw "$case" }
    }`);
  assert.equal(run.status, 0, run.stderr);
  const machine = read('ops/setup/machine.ps1');
  assert.match(machine, /Global\\_MSIExecute/);
  // Nobody may wait for that mark to go away by itself: read once, and removed
  // together with the undo script of this very attempt.
  assert.equal((machine.match(/InProgress/g).length), 4);
});

test('the rehearsal of the cuts runs from start to end with the shapes seen on Windows', () => {
  const run = pwsh('-File', 'tests/cuts-shape.ps1', '-Work', mkdtempSync(join(tmpdir(), 'cuts-')));
  assert.equal(run.status, 0, run.stdout + run.stderr);
  assert.match(run.stdout, /Cuts rehearsal passed; \d+ rows in 7 parts/);
});

test('only what is proved to be ours is stopped or deleted', () => {
  const dir = mkdtempSync(join(tmpdir(), 'config-'));
  const run = pwsh('-Command', `. ./ops/setup/machine.ps1
    $InstallerScripts = '${dir}'; $InstallerBase = 'TestDrive'; $SetupRoot = 'C:\\Program Files\\GourmelyPrint Setup'
    $script:log = @(); $script:stopped = @(); $script:clients = @(); $script:busy = $false; $script:mark = $null; $script:markGone = $false
    function Write-SetupLog($Stage) { $script:log += $Stage }
    function Update-Notice {}; function Start-Sleep {}
    function Get-InstallerState { if ($script:busy) { 'busy' } else { 'idle' } }
    function Get-InstallerClients { $script:clients }
    function Get-CimInstance { [pscustomobject]@{ ProcessId = 900 } }
    function Stop-Process($Id) { $script:stopped += $Id }
    function Test-Path($LiteralPath) { $LiteralPath -like '*InProgress' -and $null -ne $script:mark }
    function Get-Item($LiteralPath) { $key = [pscustomobject]@{}; $key | Add-Member ScriptMethod GetValueNames { @('ProductName') }; $key | Add-Member ScriptMethod GetValue { $script:mark }; $key }
    $remove = Get-Command Remove-Item -CommandType Cmdlet
    function Remove-Item($LiteralPath, [switch]$Force, [switch]$Recurse) { if ($LiteralPath -like '*InProgress') { $script:markGone = $true } else { & $remove -LiteralPath $LiteralPath -Force } }
    function Check($ok) { if (!$ok) { throw "line $($MyInvocation.ScriptLineNumber): $($script:log -join ', ')" } }
    function Script($Name, $Text, $Encoding) { [IO.File]::WriteAllBytes((Join-Path $InstallerScripts $Name), [byte[]](1,2,3) + $Encoding.GetBytes($Text)) }
    function Left { @([IO.Directory]::GetFiles($InstallerScripts) | ForEach-Object { [IO.Path]::GetFileName($_) } | Sort-Object) -join ' ' }
    $utf16 = [Text.Encoding]::Unicode; $ascii = [Text.Encoding]::ASCII
    $state = New-SetupState '0.2.0' @{}
    # Another program's leftover, alone.
    Script 'office.rbs' 'C:\\Program Files\\Office\\excel.exe' $utf16; $mark = 'Microsoft Office'
    Remove-Rollback $state
    Check ((Left) -eq 'office.rbs' -and !$markGone -and (Test-Leftover $state) -and ($log -like 'leftover-not-ours*'))
    # Ours and theirs together, in both ways of writing.
    Script 'ours1.rbs' 'C:\\Program Files\\GourmelyPrint Bridge\\print-bridge.exe' $utf16
    Script 'ours2.rbs' 'c:\\program files\\gourmelyprint bridge\\print-bridge.exe' $ascii
    $mark = 'GourmelyPrint Bridge'
    Remove-Rollback $state
    Check ((Left) -eq 'office.rbs' -and $markGone)
    # A mark of ours is not touched either while Windows is working.
    $markGone = $false; $busy = $true; Remove-Rollback $state; Check (!$markGone); $busy = $false
    # From before we started, or a month later: nothing to watch.
    [IO.File]::SetLastWriteTimeUtc((Join-Path $InstallerScripts 'office.rbs'), [datetime]::UtcNow.AddHours(-2))
    Check (!(Test-Leftover $state))
    # Another installation working now: nobody stops it, and nobody waits for it.
    $busy = $true
    $theirs = [pscustomobject]@{ ProcessId = 7; CommandLine = 'msiexec /i C:\\Temp\\antivirus.msi /qn' }
    $ours = [pscustomobject]@{ ProcessId = 8; CommandLine = 'msiexec /i "C:\\Program Files\\GourmelyPrint Setup\\service.msi" /qn' }
    foreach ($case in @(@($theirs), @($theirs, $ours), @())) {
      $clients = $case; $refused = $false
      try { Clear-Installer -Now } catch { $refused = $true }
      Check ($refused -and !$stopped.Count)
    }
    $clients = @($theirs); $clock = [Diagnostics.Stopwatch]::StartNew(); try { Clear-Installer } catch {}; Check ($clock.Elapsed.TotalSeconds -lt 5)
    # Ours, and only ours, and the Windows process that works for it.
    $clients = @($ours); Clear-Installer -Now; Check (($stopped -join ' ') -eq '8 900')`);
  assert.equal(run.status, 0, run.stderr);
});

test('a product code is written as Windows Installer writes it', () => {
  // The example that Microsoft uses for Office: {90120000-0011-0000-0000-0000000FF1CE}.
  const run = pwsh('-Command', `. ./ops/setup/machine.ps1
    ConvertTo-Packed '{90120000-0011-0000-0000-0000000FF1CE}'; ConvertTo-Packed '{12baec8a-ee4c-5a9a-ab76-9574525c0beb}'`);
  assert.equal(run.status, 0, run.stderr);
  assert.deepEqual(run.stdout.trim().split(/\s+/), ['00002109110000000000000000F01FEC', 'A8CEAB21C4EEA9A5BA67594725C5B0BE']);
});

test('the way back does not need the kit, the history or a readable state', () => {
  const setup = read('ops/setup/setup.ps1');
  assert.match(setup, /if \(!\$Resume -and !\$GoBack\) { Assert-Kit }\ntry { \. "\$SetupRoot\\history\.ps1" } catch/);
  const dir = mkdtempSync(join(tmpdir(), 'state-'));
  const run = pwsh('-Command', `. ./ops/setup/machine.ps1
    $SetupRoot = '${dir}'
    if (Read-State) { throw 'invented' }
    $state = New-SetupState '0.2.0' ([pscustomobject]@{ Kind='legacy'; Version='0.1.9' })
    $state.Phase = 'prepared'; Save-State $state
    $state.Phase = 'installing'; Save-State $state
    if ((Read-State).Phase -ne 'installing') { throw 'lost' }
    foreach ($damage in '', '{"Phase":', '{}', ([string][char]0 * 200)) {
      [IO.File]::WriteAllText((Join-Path $SetupRoot 'state.json'), $damage)
      $back = Read-State
      if ($back.Phase -ne 'installing' -or $back.Before.Version -ne '0.1.9') { throw "not recovered from <$damage>" }
    }`);
  assert.equal(run.status, 0, run.stderr);
});

test('two double clicks: the second one touches nothing', () => {
  const setup = read('ops/setup/setup.ps1');
  const outside = setup.split('# ---- the installer on this computer')[0];
  const lock = outside.indexOf('$lock = Enter-Setup');
  for (const change of ['Remove-Task $ResumeTask', 'Remove-Folder', '[IO.Directory]::Move']) assert.ok(outside.indexOf(change) > lock, change);
  assert.doesNotMatch(read('ops/setup/machine.ps1').match(/\$LockFile = .*/)[0], /GourmelyPrint Setup\\/);
});

test('a quiet minute is a minute without a ticket, also without a queue', () => {
  const dir = mkdtempSync(join(tmpdir(), 'quiet-'));
  mkdirSync(join(dir, 'station'));
  const run = pwsh('-Command', `. ./ops/setup/machine.ps1
    $StationConfig = '${join(dir, 'station', 'config.json')}'
    $ledger = '${join(dir, 'station', 'print-jobs.jsonl')}'
    [IO.File]::WriteAllText($ledger, 'x')
    $script:now = [datetime]'2026-12-31T20:00:00'; $script:slept = 0; $script:jobs = @(); $script:busy = 0
    function Get-CimInstance { $script:jobs }
    function Update-Notice {}
    function Start-Sleep($Seconds) { $script:slept += $Seconds
      if ($script:busy) { $script:busy--; [IO.File]::SetLastWriteTime($ledger, [datetime]::Now) }
      else { [IO.File]::SetLastWriteTime($ledger, [IO.File]::GetLastWriteTime($ledger).AddSeconds(-$Seconds)) } }
    [IO.File]::SetLastWriteTime($ledger, [datetime]::Now.AddSeconds(-3)); Wait-PrintersQuiet
    if ($slept -lt 54) { throw "only $slept seconds" }
    # Tickets that keep coming start the minute again.
    $slept = 0; $busy = 10; [IO.File]::SetLastWriteTime($ledger, [datetime]::Now); Wait-PrintersQuiet
    if ($slept -lt 84) { throw "only $slept seconds" }
    # A job stuck since April is nobody's ticket; one from now is.
    $slept = 0; $jobs = @([pscustomobject]@{ TimeSubmitted = [datetime]'2026-04-12' }); Wait-PrintersQuiet
    if ($slept) { throw 'waited for an old job' }`);
  assert.equal(run.status, 0, run.stderr);
});

test('the notice always closes by itself', () => {
  const notice = read('ops/setup/aviso.ps1');
  assert.match(notice, /NO APAGUEN ESTE COMPUTADOR/);
  assert.match(notice, /\$script:closing -and \$now -gt \$script:closing\) -or \$silent -gt 240 -or .*TotalMinutes -gt 20/);
  assert.match(notice, /'Escape'/);
  for (const word of ['instalando', 'listo', 'regreso', 'sin-cambios']) assert.ok(notice.includes(`'${word}'`));
});

test('going back opens only the parts of our own product, and closes each one', () => {
  const machine = read('ops/setup/machine.ps1');
  const remove = machine.slice(machine.indexOf('function Remove-Registration('), machine.indexOf('function Restore-OldProgram('));
  // Get-ChildItem leaves a key open for every program of the computer.
  assert.doesNotMatch(machine, /Get-ChildItem[^\n]*Components/);
  assert.match(remove, /Get-PackageParts \$Code \| ForEach-Object { ConvertTo-Packed \$_ }/);
  assert.match(remove, /try { \$mine = \$null -ne \$part\.GetValue\(\$packed\) } finally { \$part\.Close\(\) }/);
  assert.match(remove, /finally { \$all\.Close\(\) }/);
  // If the package cannot be asked, it still walks them, one at a time.
  assert.match(remove, /if \(!\$names\.Count\) { \$names = \$all\.GetSubKeyNames\(\) }/);
  assert.match(machine, /finally {\n +for \(\$i = \$held\.Count - 1;[^\n]+ReleaseComObject/);
  // First it prints again; only then this.
  const flow = read('ops/setup/flow.ps1');
  assert.ok(flow.indexOf('Restore-OldProgram $before') < flow.indexOf('Remove-NewRegistration'));
  // The measure on Windows is of the lab only, and never builds or signs.
  const yaml = read('.github/workflows/return-lab.yml');
  assert.match(yaml, /branches: \[lab\/m649-return\]/);
  assert.doesNotMatch(yaml, /secrets[.:]|: write|cargo|tauri|release\.yml/i);
});
