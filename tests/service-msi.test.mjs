import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';

// Compare source lines, never rewrite the files that WiX or Windows consumes.
function readContract(path) {
  return readFileSync(new URL(`../${path}`, import.meta.url), 'utf8').replace(/\r\n/g, '\n');
}

test('isolated hosted MSI build from the pinned Tauri release, never a publication', () => {
  const yaml = readContract('.github/workflows/service-msi.yml');
  assert.match(yaml, /branches: \[lab\/m649-combined\]/);
  assert.match(yaml, /permissions:\s+contents: read\s+jobs:/);
  assert.match(yaml, /runs-on: windows-latest/);
  assert.match(yaml, /75b4cb1270b13888224152e144671a5d64987a14/);
  assert.match(yaml, /npm run tauri -- build --bundles msi/);
  assert.match(yaml, /--lib windows_acl::handoff::tests/);
  assert.equal(yaml.match(/persist-credentials: false/g)?.length, 8);
  assert.doesNotMatch(yaml, /secrets|self-hosted|workflow_dispatch/i);
});

test('MSI service identity, order, rollback, lab guard and failure probes', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/service-msi.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 20000,
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr + result.stdout);
  assert.match(result.stdout, /MSI probes passed/);
});

test('MSI lab refuses before touching this computer, even if launched outside CI', () => {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'ops/msi/lab.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 20000,
    env: { ...process.env, LAB_ENVIRONMENT: 'not-hosted' },
  });
  assert.ifError(result.error);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Disposable hosted Windows runner required/);
});

test('block outbound legacy update checks only after hosted guard, before install', () => {
  const lab = readContract('ops/msi/lab.ps1');
  const guard = lab.indexOf('Assert-LabRunner');
  const rule = lab.indexOf('New-NetFirewallRule');
  assert.ok(guard >= 0 && guard < rule && rule < lab.indexOf('Transaction service'));
  assert.match(lab, /-Program \$exe -Direction Outbound -Action Block/);
});


test('the real WiX template is linked before compiling either Rust application', () => {
  const yaml = readContract('.github/workflows/service-msi.yml').split('\n  packages:')[1]
    .replace('. ./candidate/ops/msi/preflight.ps1', () => readContract('ops/msi/preflight.ps1'));
  const probe = yaml.indexOf('npm run tauri -- bundle --bundles msi');
  const lookup = yaml.indexOf("Resolve-LabWix (Join-Path $env:LOCALAPPDATA 'tauri')");
  const packages = [...yaml.matchAll(/\.\/ops\/msi\/build\.ps1/g)].map(m => m.index);
  const build = yaml.indexOf('npm run tauri -- build --bundles msi');
  const tests = yaml.indexOf('cargo test --release');
  assert.equal(packages.length, 2);
  assert.ok(probe >= 0 && probe < lookup && lookup < packages[0] && packages[0] < build);
  assert.ok(build < packages[1] && packages[1] < tests);
  assert.doesNotMatch(yaml, /WixTools/);
});

test('the Windows compiler gets names relative to the same working directory as the probe', () => {
  const yaml = readContract('ops/msi/preflight.ps1');
  assert.match(yaml, /Push-Location \$probeBin[\s\S]+Set-Content -LiteralPath 'Probe.cs'[\s\S]+\/out:print-bridge\.exe Probe\.cs\s+\$stub = \(Get-Item -LiteralPath 'print-bridge\.exe'\).FullName\s+Pop-Location/);
  assert.doesNotMatch(yaml, /\$probe\/Probe\.cs/);
});

test('combined Windows run requires the expiry and replay proof, not a zero-test match', () => {
  const yaml = readContract('.github/workflows/service-msi.yml');
  assert.match(yaml, /relay::tests::local_certificate_expiry_keeps_relay_and_restart_replay_safe -- --exact[\s\S]+1 passed/);
});

test('SCM and worker recover separately, keeping the updater isolated from the fresh fixture', () => {
  const lab = readContract('ops/msi/lab.ps1');
  assert.match(lab, /Get-TrialOwner/);
  assert.match(lab, /\$fresh\.Kill\(\)[\s\S]+\$parent\.Kill\(\)[\s\S]+\$replacement\.WaitForExit/);
  assert.match(lab, /Healthy \$thisVersion \$false[\s\S]+Rename-Item -LiteralPath \$updates[\s\S]+Transaction legacy\s+Assert-Version '0\.1\.9'/);
  assert.match(readContract('ops/msi/trial-lab.ps1'), /refs\/heads\/lab\/m649-combined/);
  assert.match(readContract('src-tauri/src/service.rs'), /service_supervisor::run\([\s\S]+serve_wss\(settings, relay, true\)/);
  assert.match(readContract('src-tauri/src/lib.rs'), /serve_wss\(settings, server_relay, false\)/);
});

test('only the tested MSI and its checksum leave a green disposable lab', () => {
  const workflow = readContract('.github/workflows/service-msi.yml');
  const guard = workflow.lastIndexOf('. ./candidate/ops/msi/preflight.ps1');
  const preflight = readContract('ops/msi/preflight.ps1');
  assert.ok(preflight.indexOf('Assert-LabRunner') > 0 && preflight.indexOf('Assert-LabRunner') < preflight.indexOf('npm ci'));
  assert.ok(guard > 0 && guard < workflow.indexOf('Start-Service Spooler'));
  assert.match(workflow, /hosted_windows_queue -- --ignored --exact[\s\S]+1 passed/);
  assert.ok(workflow.indexOf('name: msi-proof') > workflow.indexOf('run: ./ops/msi/lab.ps1'));
  const job = id => workflow.split(`\n  ${id}:\n`)[1].split(/\n  [a-z]+:\n/)[0];
  assert.match(job('setup'), /ops\/setup\/lab\.ps1 -Kit \(Resolve-Path kit\)/);
  assert.match(job('cuts'), /ops\/setup\/cuts\.ps1 -Kit/);
  // Split between computers, and nothing lost in the split.
  const cases = [...readContract('ops/setup/lab.ps1').matchAll(/^Case '(\d)\. /gm)].map(m => m[1]);
  assert.match(job('setup'), new RegExp(`case: \\[${cases.join(', ')}\\]`));
  const parts = job('cuts').match(/part: \[([\d, ]+)\]/)[1].split(', ');
  assert.deepEqual(parts, parts.map((_, i) => String(i + 1)));
  assert.match(job('cuts'), new RegExp(`-Of ${parts.length}\\n`));
  for (const id of ['setup', 'cuts']) assert.match(job(id), /fail-fast: false/);
  assert.match(job('candidate'), /test "\$rows" -ge 27 && test "\$inside" -ge 5/);
  // The bytes for a shop are built once, with the full optimizer.
  assert.doesNotMatch(job('packages'), /CARGO_PROFILE/);
  assert.match(job('msi'), /hosted_ticket_survives_a_spooler_restart -- --ignored --exact[^]+1 passed/);
  // Nothing is kept for a shop unless every rehearsal passed, with equal bytes.
  const last = job('candidate');
  assert.match(last, /^    needs: \[busy, updater, packages, msi, setup, cuts\]\n/);
  assert.doesNotMatch(last, /always\(\)|cancelled\(\)|continue-on-error/);
  assert.ok(last.indexOf('all/msi-proof/SHA256SUMS') < last.indexOf('name: definitive-candidate'));
  for (const name of ['definitive-candidate', 'service-msi-combined-lab-only']) {
    assert.equal(workflow.split(`name: ${name}\n`).length, 2);
    assert.ok(last.includes(`name: ${name}\n`));
  }
  assert.match(workflow, /hosted_windows_queue -- --ignored --exact/);
  const script = readContract('ops/msi/lab.ps1');
  assert.ok(script.indexOf('/printers/access') > script.indexOf("Healthy $thisVersion $true"));
  assert.match(script, /curl.exe --http1.1/);
  assert.match(script, /\/printers\/access/);
  const firstHash = script.indexOf('Get-FileHash $serviceMsi');
  const install = script.indexOf('\nTransaction service\n');
  const restored = script.lastIndexOf("Healthy '0.1.9'");
  const lastHash = script.lastIndexOf('Get-FileHash $serviceMsi');
  assert.ok(firstHash >= 0 && firstHash < install && install < restored && restored < lastHash);
  assert.ok(lastHash < script.indexOf("Set-Content -LiteralPath (Join-Path $env:RUNNER_TEMP 'SHA256SUMS')"));
  assert.match(workflow, /if-no-files-found: error/);
  assert.doesNotMatch(script, /StartDoc|WritePrinter|Out-Printer/);
});

test('fast busy pair first; an inconclusive refusal cannot publish even after a healthy recovery', () => {
  const workflow = readContract('.github/workflows/service-msi.yml');
  const lab = readContract('ops/msi/lab.ps1');
  assert.ok(workflow.indexOf('\n  busy:') > 0 && workflow.indexOf('\n  busy:') < workflow.indexOf('\n  msi:'));
  assert.match(workflow, /\n  packages:\s+needs: busy\n/);
  assert.match(workflow, /\n  msi:\s+needs: packages\n/);
  assert.match(workflow, /-BusyOnly/);
  assert.match(lab, /Transaction service -Busy[\s\S]*?finally \{[\s\S]*?Healthy '0\.1\.9' \$true/);
  const paired = lab.slice(lab.indexOf('Real paired desktop intact'));
  assert.ok(paired.indexOf('Transaction service\n') > paired.indexOf('Real paired desktop intact'));
  assert.ok(lab.lastIndexOf('if (!$busyProved)') > lab.lastIndexOf('Healthy '));
  assert.ok(lab.lastIndexOf('if (!$busyProved)') < lab.indexOf('SHA256SUMS'));
});

test('the next MSI and fault injector stay in the hosted lab, never in the trial artifact', () => {
  const lab = readContract('ops/msi/lab.ps1');
  const yaml = readContract('.github/workflows/service-msi.yml');
  assert.doesNotMatch(readContract('ops/msi/service.wxs'), /WixFailWhenDeferred|WIXFAILWHENDEFERRED/);
  assert.match(yaml, /build-next\.ps1/);
  assert.doesNotMatch(yaml.slice(yaml.indexOf('uses: actions/upload-artifact')), /next\.msi/i);
  assert.match(lab, /Invoke-UpgradeProbe \$false[\s\S]+Invoke-UpgradeProbe \$true[\s\S]+Transaction legacy\s+Assert-Version \'0\.1\.9\'[\s\S]+\nInvoke-RestrictedTrial\s/);
  assert.match(readContract('ops/msi/build-next.ps1'), /WixFailWhenDeferred/);
});

test('each paired service health check requires a live updater without stopping the service', () => {
  const lab = readContract('ops/msi/lab.ps1');
  const health = lab.slice(lab.indexOf('function Healthy('), lab.indexOf('return $worker'));
  assert.match(health, /if \(\$version -eq \$thisVersion\) \{[\s\S]+?Unexpected SCM configuration or ACL warning'[\s\S]+?if \(\$paired\) \{ Wait-PairedHeartbeat \$svc\.ProcessId \$worker \}\s*\} elseif/);
  const probe = readContract('ops/msi/upgrade.ps1');
  assert.match(probe, /\$id = Get-ServiceProduct\s+\$before = Get-UpgradeSnapshot\s+if \(\$Paired -and !\$before\.updateFiles\)/);
  assert.equal(probe.match(/Assert-UpgradeSnapshot \$before \(Get-UpgradeSnapshot\)/g)?.length, 2);
});

test('upgrade proof rejects unrelated MSI failures, early aborts and changed ownership', () => {
  const probe = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', 'tests/service-upgrade.ps1'], {
    cwd: new URL('../', import.meta.url), encoding: 'utf8', timeout: 10000,
  });
  assert.equal(probe.status, 0, probe.stderr + probe.stdout);
  assert.ok(probe.stdout.includes('Live ledger snapshots passed; Windows sharing control=' +
    (process.platform === 'win32' ? 'True' : 'False')));
  const workflow = readContract('.github/workflows/service-msi.yml');
  assert.match(workflow, /\.\/candidate\/tests\/service-upgrade\.ps1[\s\S]*?\.\/candidate\/ops\/msi\/lab\.ps1 -BusyOnly/);
  assert.match(probe.stdout, /upgrade probes passed/);
});

test('the logon entry stays silent; only the Start menu asks for the status window', () => {
  const wxs = readContract('ops/msi/service.wxs');
  assert.match(wxs, /<Shortcut Id="Viewer"[^>]*Arguments="--status"[^>]*Advertise="yes"/);
  assert.match(wxs, /<Shortcut Id="Connect"[^>]*Name="Conectar GourmelyPrint"[^>]*Arguments="--connect"/);
  const main = readContract('src-tauri/src/main.rs');
  assert.match(main, /Mode::Startup => \{\s+print_bridge_lib::service_viewer::startup\(\)/);
  const viewer = readContract('src-tauri/src/service_viewer.rs');
  // No window may outlive its reader and keep the installed image in use.
  assert.match(viewer, /fn close_after[\s\S]+?process::exit\(0\)/);
  assert.equal(viewer.match(/MessageBoxW\(/g)?.length, 1);
});

test('the outgoing MSI owns rollback; the probe only observes startup and health', () => {
  const probe = readContract('ops/msi/upgrade.ps1');
  assert.doesNotMatch(probe, /Start-Service|Restart-Service|sc(?:\.exe)?\s+start|\.StartService\(/i);
  assert.doesNotMatch(probe, /Stop-ProbeService|Stop-Service|\.Kill\(/);
  assert.match(probe, /Assert-ViewerRefusal \$Paired[\s\S]+Transaction next -InjectFailure[\s\S]+?Healthy \$thisVersion \$Paired/);
  assert.match(probe, /Transaction next -Viewer[\s\S]+?\.ProcessId -ne \$supervisor/);
  assert.match(probe, /\$viewer\.Dispose\(\)[\s\S]+?Healthy \$thisVersion \$Paired[\s\S]+?\(Get-TrialOwner\) -ne \$engine/);
  assert.match(readContract('ops/msi/conditions.ps1'), /Assert-LinkedRollback \$session/);
});

test('use Windows Installer itself on the linked guard without installing a foreign service', () => {
  const probe = readContract('ops/msi/conditions.ps1');
  const policy = readContract('ops/msi/guard.ps1');
  const reader = readContract('ops/msi/LinkedMsi.cs');
  assert.ok(probe.indexOf('Assert-LabRunner') > 0 && probe.indexOf('Assert-LabRunner') < probe.indexOf('Add-Type'));
  assert.deepEqual((probe + policy).match(/Write-Host .*/g), ['Write-Host "Linked MSI guard: $label = $expected"']);
  assert.match(probe, /Assert-LinkedService \$session/);
  assert.match(probe, /finally\s*{\s*\$session\.Dispose\(\)/);
  assert.match(reader, /MsiOpenPackageExW\(path, 1, out/);
  assert.match(reader, /MsiEvaluateConditionW\(package, condition\)/);
  assert.doesNotMatch(probe + policy + reader, /DoAction|InstallProduct|Start-Service|ComObject/);
  assert.match(policy, /foreign-account[\s\S]*foreign-image[\s\S]*wrong-product/);
  assert.equal((policy.match(/^\s*Check-Guard /gm) ?? []).length, 10);
  assert.match(readContract('ops/msi/preflight.ps1'), /conditions\.ps1/);
});

test('the disposable interlock must still run when a caller supplies a false service owner', () => {
  const harness = readContract('ops/msi/lab.ps1');
  assert.match(harness, /if \(\$BusyOnly -and \$Busy\)[\s\S]{0,90}SERVICEPRODUCT=\{[a-f0-9-]{36}\}/i);
  assert.match(readContract('ops/msi/guard.ps1'), /SetSERVICEPRODUCT[\s\S]+AppSearch/);
});

test('Windows starts the service again after every failure, also one that the service reports', () => {
  const wxs = readContract('ops/msi/service.wxs');
  // Windows repeats the last action, so three restarts mean no last attempt.
  assert.match(wxs, /FirstFailureActionType="restart" SecondFailureActionType="restart"\s+ThirdFailureActionType="restart"/);
  // A service that reports STOPPED with an error is not restarted by Windows.
  assert.match(readContract('src-tauri/src/service.rs'), /if code != 0 \{[^}]*std::process::exit\(code as i32\);\s+\}[^]*report\(SERVICE_STOPPED, code\)/);
  assert.match(readContract('ops/msi/lab.ps1'), /sc\.exe qfailure GourmelyPrint[^]*foreach \(\$crash in 2\.\.5\)/);
});

test('the pairing code never travels in a command line, and only an administrator reaches the service', () => {
  const connect = readContract('src-tauri/src/service_connect.rs').split('#[cfg(test)]')[0];
  assert.match(connect, /O:\{service\}D:P\(A;;GA;;;SY\)\(A;;GA;;;BA\)\(A;;GA;;;\{service\}\)/);
  assert.match(connect, /first_pipe_instance\(first\)[\s\S]+reject_remote_clients\(true\)[\s\S]+create\(name, owner, true\)\?/);
  assert.match(connect, /ask_on\(PIPE, &service_sid\(\)\?, request\)[\s\S]+if owner\(&pipe\)\? != expected/);
  // One pipe per caller: a used one cuts off everybody after the first.
  assert.doesNotMatch(connect, /\.disconnect\(\)/);
  assert.match(readContract('src-tauri/src/service_connect.rs'), /async fn every_caller_is_answered_and_not_only_the_first/);
  for (const line of connect.match(/tracing::\w+!\([^;]*;/g)) assert.doesNotMatch(line, /code|token|reply|request\b.*%/);
  assert.match(readContract('src-tauri/src/service_window.rs'), /w!\("runas"\),\s+program\.as_ptr\(\),\s+w!\("--connect"\)/);
});

test('when only the scripts changed, the approved package goes through everything and nothing is built for a shop', () => {
  const caller = readContract('.github/workflows/scripts-lab.yml');
  assert.match(caller, /branches: \[lab\/m649-scripts\]/);
  assert.match(caller, /uses: \.\/\.github\/workflows\/service-msi\.yml\n    with:\n      approved: true/);
  assert.doesNotMatch(caller, /secrets|: write|cargo/i);
  const packages = readContract('.github/workflows/service-msi.yml').split('\n  packages:\n')[1].split('\n  msi:\n')[0];
  // Built or taken, never both, and what is taken is compared first.
  assert.match(packages, /name: Build stock 0\.1\.9 and the service package\n        if: \${{ !inputs\.approved }}/);
  assert.match(packages, /name: Put the scripts of this commit around the approved package\n        if: \${{ inputs\.approved }}/);
  assert.match(packages, /DD004EBDE30E04AB02E5BFD70E6614748644FFFB4591EA0D26D0CBD0AE5B0B3B[\s\S]+throw "Not the approved[\s\S]+pack\.mjs/);
  // What is signed for the shops still comes from the branch that builds.
  assert.match(readContract('ops/feed/provenance.mjs'), /head_branch === 'lab\/m649-combined'/);
});
