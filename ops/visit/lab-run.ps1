# Lab only. Starts the rehearsal apart from the step of GitHub, with a limit, and
# writes how it ended. The steps that follow only look and keep what they see.
param([Parameter(Mandatory)][string]$Candidate, [Parameter(Mandatory)][string]$Legacy, [Parameter(Mandatory)][string]$Road, [Parameter(Mandatory)][string]$Package, [switch]$Work)
$ErrorActionPreference = 'Stop'
$keep = Join-Path $env:RUNNER_TEMP 'evidence'
if (!$Work) {
    [void](New-Item -ItemType Directory -Force $keep)
    # Without inherited channels, or the step would wait for it.
    $me = Start-Process pwsh -ArgumentList "-NoProfile -File `"$PSCommandPath`" -Candidate `"$Candidate`" -Legacy `"$Legacy`" -Road $Road -Package $Package -Work" -PassThru -WindowStyle Hidden
    Write-Host "started, process $($me.Id)"
    exit 0
}
$watch = Start-Process pwsh -ArgumentList "-NoProfile -File `"$PSScriptRoot\lab-watch.ps1`" -Out `"$keep\machine.txt`" -Stop `"$keep\exit.txt`"" -PassThru -WindowStyle Hidden
$lab = Start-Process pwsh -ArgumentList "-NoProfile -File `"$PSScriptRoot\lab.ps1`" -Candidate `"$Candidate`" -Legacy `"$Legacy`" -Road $Road -Package $Package" -PassThru -RedirectStandardOutput "$keep\lab.log" -RedirectStandardError "$keep\lab.err"
$null = $lab.Handle
$code = 1
if ($lab.WaitForExit(13 * 60000)) { $code = $lab.ExitCode } else {
    [IO.File]::WriteAllLines("$keep\stuck.txt", [string[]]@(Get-CimInstance Win32_Process | Sort-Object CreationDate | ForEach-Object { "$($_.ProcessId) parent=$($_.ParentProcessId) session=$($_.SessionId) $($_.CreationDate.ToString('HH:mm:ss')) $($_.Name) $($_.CommandLine)" }))
    $lab.Kill($true)
    $code = 90
}
[IO.File]::WriteAllText("$keep\exit.txt", [string]$code)
[void]$watch.WaitForExit(10000)
