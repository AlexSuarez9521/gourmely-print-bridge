import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";

const read = name => readFileSync(new URL("../" + name, import.meta.url), "utf8");

test("the executable has only read-only printer entry points and no transport", () => {
  const s = read("ops/inspect/Inspect.cs");
  assert.deepEqual(Array.from(s.matchAll(/extern bool (\w+)\(/g), m => m[1]),
    ["EnumPrinters", "OpenPrinter", "ClosePrinter"]);
  assert.equal(s.match(/DllImport/g).length, 3);
  assert.doesNotMatch(s, /StartDoc|WritePrinter|SetPrinter|Exercise|System\.Net|Process\.Start/);
  assert.match(s, /SessionId != 0/);
  assert.match(s, /S-1-5-19/);
});

test("no print or port management, no default station or automatic startup", () => {
  const start = read("ops/inspect/Start.ps1");
  const undo = read("ops/inspect/Undo.ps1");
  assert.doesNotMatch(start + undo, /(?:Add|Remove|Set|Restart)-Printer|PrintJob|StartDoc|Exercise|Restart-(?:Service|Computer)|TcpClient|TcpListener|ExecutionPolicy|Recurse/i);
  assert.match(start, /start= demand/);
  assert.match(start, /LocalService/);
  assert.match(start, /GetOwnerSid/);
  assert.match(start, /Get-FileHash/);
  assert.match(start, /finally/);
  assert.match(undo, /Unexpected service binding/);
});

test("isolated branch keeps only the verified executable, checksum and two scripts", () => {
  const s = read(".github/workflows/inspect.yml");
  assert.match(s, /branches: \[lab\/m355-inspect\]/);
  assert.match(s, /contents: read/);
  assert.match(s, /persist-credentials: false/);
  assert.doesNotMatch(s,/secrets|pull_request|workflow_dispatch|Add-Printer|StartDoc|release/i);
  assert.deepEqual(s.split("path: |")[1].trim().split(/\s+/),
    ["ops/inspect/Inspect.exe","ops/inspect/SHA256.txt","ops/inspect/Start.ps1","ops/inspect/Undo.ps1"]);
});

test("compile the service and exercise alias selection and isolated cleanup controls", () => {
  const r = spawnSync("pwsh", ["-NoProfile","-File","tests/inspect.ps1"], {encoding:"utf8"});
  assert.equal(r.status,0,r.stderr);
  assert.match(r.stdout,/inspection controls passed/);
});
