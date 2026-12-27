import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
const read = (path) => readFileSync(new URL("../" + path, import.meta.url), "utf8");

test("only the disposable hosted branch, no kit or release", () => {
  const flow = read(".github/workflows/job-notices.yml");
  assert.match(flow, /push:\s+branches: \[lab\/m355-notices\]/);
  assert.match(flow, /github.repository == 'AlexSuarez9521\/gourmely-print-bridge'/);
  assert.match(flow, /runs-on: windows-latest/);
  assert.match(flow, /runner.environment/);
  assert.match(flow, /persist-credentials: false/);
  assert.match(flow, /contents: read/);
  assert.doesNotMatch(flow, /workflow_dispatch|secrets|pull_request|artifact|release|write:|self-hosted/i);
});

test("guard the disposable queue, supervise each job and log all rows before removal", () => {
  const ps = read("ops/notices/Run.ps1");
  const cs = read("ops/notices/NoticeLab.cs");
  assert.match(ps, /^Assert-Hosted$/m);
  assert.ok(ps.search(/^Assert-Hosted$/m) < ps.indexOf("Add-PrinterDriver"));
  for (const token of ["GITHUB_ACTIONS", "GITHUB_EVENT_NAME", "LAB_ENVIRONMENT", "GITHUB_REF", "GITHUB_REPOSITORY"]) {
    assert.ok(ps.includes(token) && cs.includes(token), token);
  }
  assert.match(ps, /GITHUB_WORKFLOW_REF/);
  assert.match(ps, /before -eq \$after/);
  assert.match(ps, /\[guid\]::NewGuid\(\)/i);
  assert.match(ps, /HostAddress -cne '127\.0\.0\.1'/);
  assert.match(ps, /Protocol -ne 1/);
  assert.match(ps, /PortNumber -ne/);
  assert.match(ps, /Restart-Service -Name Spooler/);
  assert.match(ps, /DocumentName -cne/);
  assert.ok(ps.indexOf("Write-Host \"result ") > 0);
  assert.ok(ps.indexOf("Write-Host \"result ") < ps.indexOf("Remove-PrinterPort"));
  assert.doesNotMatch(ps + cs, /Start-Process|Remove-Item|Stop-Process|New-Service|Restart-Computer|Set-PrinterPort|Invoke-WebRequest|Add-PrinterPort.*-ComputerName/);
  for (const call of ["FindFirstPrinterChangeNotification", "FindNextPrinterChangeNotification",
    "FreePrinterNotifyInfo", "FindClosePrinterChangeNotification", "SetJob", "GetJob", "SetPrinter"]) {
    assert.ok(cs.split(call + "(").length >= 3, call);
  }
  assert.match(cs, /LingerOption\(true, 0\)/);
  assert.match(cs, /IPAddress.Loopback/);
  assert.equal(cs.split("WritePrinter(").length, 3);
});

test("parse both scripts and exercise only pure safety and evidence logic", () => {
  const r = spawnSync("pwsh", ["-NoProfile", "-NonInteractive", "-File", "tests/job-notices.ps1"],
    { encoding: "utf8", timeout: 30000 });
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /notice controls verified/);
});
