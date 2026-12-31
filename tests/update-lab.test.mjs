import { strict as assert } from 'node:assert';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const cwd = new URL('../', import.meta.url);

test('updater rehearsal has one branch, read-only checkout and no publication', () => {
  const source = readFileSync(new URL('.github/workflows/service-update-lab.yml', cwd), 'utf8');
  const entry = readFileSync(new URL('.github/workflows/service-msi.yml', cwd), 'utf8');
  assert.match(entry, /branches: \[lab\/m649-combined\]/);
  assert.match(entry, /\n  updater:\s+needs: busy\s+uses: \.\/\.github\/workflows\/service-update-lab\.yml\s/);
  assert.match(entry, /\n  msi:\s+needs: \[busy, updater\]/);
  assert.match(entry, /success\(\) && needs\.busy\.result == 'success' && needs\.updater\.result == 'success'\s+uses: actions\/upload-artifact/);
  assert.match(entry, /node --test tests\/setup\.test\.mjs tests\/service-msi\.test\.mjs tests\/trial-channel\.test\.mjs tests\/trial-desktop\.test\.mjs tests\/trial-flow\.test\.mjs tests\/trial-history\.test\.mjs/);
  assert.match(source, /on:\s+workflow_call:\s+permissions:/);
  assert.doesNotMatch(source, /^\s*(push|ref|secrets):/m);
  assert.match(source, /permissions:\s+contents: read\s+jobs:/);
  assert.match(source, /runs-on: windows-latest/);
  assert.match(source, /persist-credentials: false/);
  assert.match(source, /LAB_ENVIRONMENT: \$\{\{ runner.environment \}\}/);
  assert.doesNotMatch(source, /upload-artifact|secrets|self-hosted|workflow_dispatch|write:/i);
  const lab = readFileSync(new URL('ops/update-lab.ps1', cwd), 'utf8');
  assert.match(lab, /cargo clean .* -p print-bridge/);
  assert.match(lab, /cargo build --release --locked --bin print-bridge --features tauri\/custom-protocol,service-lab/);
  assert.match(lab, /GOURMELY_LAB_FAIL = '1'/);
  assert.match(lab, /signer @args \*> \$null/);
  assert.ok(source.indexOf('npm ci') < source.indexOf('node --test'));
  assert.doesNotMatch(lab, /-p ''/);
  assert.match(lab, /Assert-UpdateRunner [^]*Clear-LabSignerEnvironment\s+Private-Directory \$work[^]*Signer generate/);
  const preflight = lab.indexOf("Write-LabSignature 'trusted' $probe");
  assert.ok(preflight > lab.indexOf('Signer generate') && preflight < lab.indexOf('Build-Engine $version'));
});

test('only the session-zero supervisor runs the update loop and gates the worker', () => {
  const source = readFileSync(new URL('src-tauri/src/service.rs', cwd), 'utf8').replaceAll('\r\n', '\n');
  const engine = source.split('pub fn engine()')[1] ?? '';
  const parent = source.split('fn service_main(')[1].split('pub fn engine()')[0];
  assert.match(parent, /require_service_user\(\)\?;[^]*own_tree\(\)\?;[^]*service_supervisor::run\(/);
  assert.match(parent, /station: crate::windows_acl::handoff::station_for_update,/);
  const acl = readFileSync(new URL('src-tauri/src/windows_acl/handoff.rs', cwd), 'utf8');
  const lookup = acl.split('fn station_for_update()')[1].split(/\r?\n}/)[0];
  assert.match(lookup, /machine_dir\(\)[^]*managed_user_sid[^]*read_for_service/);
  assert.doesNotMatch(lookup, /load_for_service|protect_data_dir|verify_service_dir/);
  assert.match(engine, /require_service_user\(\)\?;[^]*hold_at_boot\(\);[^]*start\(\)\s+\.inspect_err\([^;]*\)\?;[^]*serve_control\(/);
  assert.match(engine, /#\[cfg\(feature = "service-lab"\)\]\s+if option_env!\("GOURMELY_LAB_FAIL"\)/);
});

test('the hosted updater requires the real Windows publication probe before service creation', () => {
  const lab = readFileSync(new URL('ops/update-lab.ps1', cwd), 'utf8');
  assert.match(lab, /cargo test --release --locked --lib windows_acl::handoff::tests::runtime_pin_allows_publication_but_not_root_replacement -- --exact --nocapture[^]*test result: ok\. 1 passed; 0 failed;[^]*Build-Engine \$version/);
  assert.match(lab, /Id=\(6490\.\.6516\)/);
});

test('updater failures expose only lab stage codes and independently sampled readiness', () => {
  const lab = readFileSync(new URL('ops/update-lab.ps1', cwd), 'utf8');
  const trace = readFileSync(new URL('src-tauri/src/update_trace.rs', cwd), 'utf8');
  const checks = readFileSync(new URL('ops/update-lab-checks.ps1', cwd), 'utf8');
  assert.match(lab, /while \(\$timer\.Elapsed\.TotalSeconds -lt 90\)[^]*Get-LabProgress \$version \$sequence[^]*Get-LabStages[^]*throw "Timeout waiting for \$version at sequence \$sequence/);
  assert.match(trace, /#\[cfg\(all\(windows, feature = "service-lab", not\(test\)\)\)\]\s*fn publish/);
  assert.doesNotMatch(trace, /format!|eprintln!|println!|Command::|std::fs/);
  const ids = [...trace.matchAll(/^\s+\w+ = (6\d{3}),/gm)].map(found => found[1]);
  assert.ok(ids.length >= 10 && new Set(ids).size === ids.length);
  for (const id of ids) assert.ok(checks.includes(id + "='"), 'Missing lab decoder: ' + id);
});

function invoke(path) {
  const result = spawnSync('pwsh', ['-NoProfile', '-NonInteractive', '-File', path], {
    cwd, encoding: 'utf8', timeout: 20000,
    env: { ...process.env, LAB_ENVIRONMENT: 'not-hosted' },
  });
  assert.ifError(result.error);
  return result;
}

test('portable probes reject stale feed evidence, retries and wrong runners', () => {
  const result = invoke('tests/update-lab.ps1');
  assert.equal(result.status, 0, result.stderr + result.stdout);
  assert.match(result.stdout, /Update lab probes passed/);
});

test('live rehearsal refuses an unsupported host before any Windows actions', () => {
  const result = invoke('ops/update-lab.ps1');
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Disposable hosted updater runner required/);
});

test('the MSI run exercises the real timing policy, not only the accelerated lab clock', () => {
  const source = readFileSync(new URL('.github/workflows/service-msi.yml', cwd), 'utf8');
  for (const name of [
    'service_poll::tests::a_cold_boot_may_catch_up_but_a_live_machine_does_not',
    'service_poll::tests::service_hybrid_start_requires_an_independent_overnight_sleep_witness',
    'service_poll::tests::service_overnight_resume_refreshes_before_the_first_heartbeat_only',
    'service_poll::tests::service_recovers_mornings_only_for_verified_offset_changes',
    'service_mode::upgrade_guard::tests::refuse_viewers_unknown_owners_and_busy_or_unknown_queues',
    'maintenance::tests::service_close_needs_a_long_idle_after_the_last_print',
    'service_update::tests::service_restart_cannot_reuse_a_previous_evening_after_interrupted_update',
    'service_supervisor::tests::service_rechecks_the_spooler_after_staging',
  ]) assert.ok(source.includes(name), name);
  assert.match(source, /cargo test --release --locked --manifest-path src-tauri\/Cargo.toml --lib \$case -- --exact[^]*1 passed; 0 failed;/);
});

test('the Windows queue probe must not be inside a Unix-only test module', () => {
  const file = new URL('src-tauri/src/service_supervisor.rs', cwd);
  const supervisor = readFileSync(file, 'utf8').replaceAll('\r\n', '\n');
  assert.match(supervisor, /#\[cfg\(test\)\]\s+mod tests \{\s+use super::\*;\s+#\[test\]\s+fn service_rechecks_the_spooler_after_staging/);
});

test('refusals require an observed poll and the matching rejection after publication', () => {
  const lab = readFileSync(new URL('ops/update-lab.ps1', cwd), 'utf8').replaceAll('\r\n', '\n');
  assert.match(lab, /Publish-LabOffer 7\nAssert-Stable [^\n]+ -Rejection 6514\n/);
  assert.match(lab, /-WrongManifest\nAssert-Stable [^\n]+ -Rejection 6515\n/);
  assert.match(lab, /-WrongImage\nAssert-Engine [^\n]+\nAssert-Stable [^\n]+ -Rejection 6516\n/);
});

test('the updater scopes its queue probe without weakening setup or the active engine gate', () => {
  const code = name => readFileSync(new URL('src-tauri/src/' + name + '.rs', cwd), 'utf8').replaceAll('\r\n', '\n');
  assert.match(code('service'), /queues: crate::service_queues::ready,/);
  assert.match(code('upgrade_guard'), /windows_runtime::queues_empty\(\)/);
  assert.match(code('service'), /maintenance::hold_at_boot\(\);[^]*service_queues::enable\(\);[^]*let _runtime = start\(\)/);
  assert.match(code('printer'), /find_printer\(printer_name\)\?;[^]*service_queues::before_print\(&printer.name\);[^]*\.print\(bytes, opts\)/);
  assert.match(code('maintenance'), /service_queues::tracked\(\)\s+&& ENGINE\.drain/);
  const reader = code('service_queues/windows');
  assert.doesNotMatch(reader, /SetJob|SetPrinter|DeletePrinter|StartDoc|WritePrinter|pDocument|pUserName/);
  assert.match(reader, /recent\([^]*OpenPrinterW\(/);
});

test('one hosted rehearsal exercises both held queues and a real, healthy switch', () => {
  const lab = readFileSync(new URL('ops/update-lab.ps1', cwd), 'utf8').replaceAll('\r\n', '\n');
  assert.match(lab, /Assert-UpdateRunner [^]*New-PausedQueue 'M649-Other'[^]*Out-Printer -Name 'M649-Other'[^]*Prepare-Feed 5 '0\.2\.1'[^]*Assert-UnchangedJob \$foreign/);
  assert.match(lab, /New-PausedQueue 'CAJA'[^]*Send-HeldTicket \$restored[^]*Prepare-Feed 9 '0\.2\.3'[^]*Assert-Stable '0\.2\.1' 9 '0\.2\.2' \$restored[^]*Wait-Active '0\.2\.3' 9 '0\.2\.3' \$restored[^]*Assert-QueueHistory[^]*Assert-UnchangedJob \$ours/);
  assert.match(lab, /Get-NetTCPConnection -State Established[^]*\.OwningProcess -ne \$worker[^]*\.Exchange\('\/print', 1,/);
  assert.doesNotMatch(lab, /Remove-PrintJob|Resume-PrintJob|Restart-PrintJob|Remove-Printer|Set-Printer|\.Resume\(/i);
});
