import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
const read = (path) => readFileSync(new URL("../" + path, import.meta.url), "utf8");

test("branch-only lab uploads only tested files, no secrets or release", () => {
  const s = read(".github/workflows/virtual-queue.yml");
  assert.match(s, /branches: \[lab\/m355-night\]/);
  assert.match(s, /contents: read/);
  assert.match(s, /persist-credentials: false/);
  assert.match(s, /Get-FileHash .*SHA256/);
  assert.match(s, /upload-artifact/);
  assert.doesNotMatch(s, /secrets|release|workflow_dispatch|pull_request|write:/i);
});

test("physical discovery has no path into document creation", () => {
  const s = read("ops/virtual/Probe.cs");
  const inspect = s.slice(s.indexOf("static string Inspect("), s.indexOf("static void Exercise("));
  assert.match(inspect, /OpenPrinter/);
  assert.doesNotMatch(inspect, /WritePrinter|StartDoc|Exercise\(/);
  assert.equal(s.match(/StartDocPrinter\(/g).length, 2);
  assert.match(s, /FindFirstPrinterChangeNotification/);
  assert.match(s, /FindNextPrinterChangeNotification/);
  assert.match(s, /FindClosePrinterChangeNotification/);
  assert.match(s, /FreePrinterNotifyInfo/);
  assert.match(s, /SessionId != 0/);
  assert.match(s, /S-1-5-19/);
});

test("safety checks, ten unique markers, notification mapping and cleanup guard", () => {
  const r = spawnSync("pwsh", ["-NoProfile", "-File", "tests/virtual-queue.ps1"], {encoding:"utf8"});
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, /virtual controls verified/);
});

test("both scripts parse, never touch existing queues, boot or station", () => {
  for (const name of ["Start", "Undo"]) {
    const s = read("ops/virtual/" + name + ".ps1");
    assert.doesNotMatch(s, /Restart-Computer|Restart-Service|Set-Printer|Invoke-WebRequest|ExecutionPolicy|Add-PrinterDriver|Remove-PrinterDriver|Remove-Item.*Recurse/i);
    assert.match(s, /GmlyVirtual/);
  }
  const s = read("ops/virtual/Start.ps1");
  assert.match(s, /NT AUTHORITY\\LocalService/);
  assert.match(s, /127\.0\.0\.1/);
  assert.match(s, /Get-FileHash/);
  assert.match(s, /finally/);
});

test("failed runs stream evidence before cleanup; the cleanup result is independent", () => {
  const flow = read(".github/workflows/virtual-queue.yml");
  const start = read("ops/virtual/Start.ps1");
  assert.doesNotMatch(flow, /\$proof = &/);
  assert.match(flow, /Write-Host \$_/);
  assert.match(start, /Write-Warning .*probe phase/);
  assert.match(start, /Write-Warning .*cleanup phase/);
  assert.match(start, /batch received=/);
});

test("the probe closes a completed TCP peer and diagnoses queue and port separately", () => {
  const start = read("ops/virtual/Start.ps1");
  const undo = read("ops/virtual/Undo.ps1");
  assert.match(start, /SelectRead/);
  assert.match(start, /connections.Remove/);
  assert.match(undo, /Get-PrintJob/);
  assert.match(undo, /queue=.*port=.*users=/);
  assert.match(undo, /port removal failed/);
  assert.doesNotMatch(undo, /Restart-Service|Stop-Process|Start-Sleep -Seconds/);
});
