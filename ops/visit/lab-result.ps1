# Lab only. How it ended: green, red, or «this machine cannot be used».
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$keep = Join-Path $env:RUNNER_TEMP 'evidence'
$code = if (Test-Path "$keep/exit.txt") { [IO.File]::ReadAllText("$keep/exit.txt").Trim() } else { 'none' }
if (Test-Path "$keep/lab.err") { Get-Content "$keep/lab.err" | Select-Object -Last 15 | ForEach-Object { Write-Host "  $_" } }
Add-Content $env:GITHUB_OUTPUT "usable=$(if ($code -eq '3') { 'false' } else { 'true' })"
switch ($code) {
    '0' { Write-Host 'passed'; exit 0 }
    '3' { Write-Host '::warning::THIS MACHINE CANNOT BE USED: its antivirus did not turn on in four minutes. Nothing was rehearsed; another machine takes over.'; exit 0 }
    '90' { Write-Host '::error::the rehearsal did not end in 13 minutes; stuck.txt has every process'; exit 1 }
    'none' { Write-Host '::error::nobody wrote how it ended'; exit 1 }
    default { Write-Host "::error::the rehearsal failed ($code)"; exit 1 }
}
