# Lab only. One look: shows what is new for a while and copies the evidence, so
# that the next step can send it away. If the machine dies, the last copy is safe.
param([int]$Seconds = 45)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$keep = Join-Path $env:RUNNER_TEMP 'evidence'; $copy = Join-Path $env:RUNNER_TEMP 'look'; $place = Join-Path $env:RUNNER_TEMP 'look.at'
function Show-New {
    if (!(Test-Path "$keep/lab.log")) { return }
    $from = if (Test-Path $place) { [long][IO.File]::ReadAllText($place) } else { 0 }
    $file = [IO.File]::Open("$keep/lab.log", 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
    try {
        [void]$file.Seek($from, 'Begin')
        $bytes = [byte[]]::new($file.Length - $from)
        $count = $file.Read($bytes, 0, $bytes.Length)
    } finally { $file.Dispose() }
    if ($count -le 0) { return }
    # Whole lines only: the rest is still being written.
    $end = [Array]::LastIndexOf($bytes, [byte]10, $count - 1, $count)
    if ($end -ge 0) {
        Write-Host ([Text.Encoding]::UTF8.GetString($bytes, 0, $end).TrimEnd())
        [IO.File]::WriteAllText($place, [string]($from + $end + 1))
    }
}
$until = [datetime]::Now.AddSeconds($Seconds)
do { Show-New; $ended = Test-Path "$keep/exit.txt"; if ($ended) { break }; Start-Sleep -Seconds 2 } while ([datetime]::Now -lt $until)
Show-New
if (Test-Path "$keep/machine.txt") { Write-Host "machine: $(Get-Content "$keep/machine.txt" | Select-Object -Last 1)" }
if (Test-Path $copy) { Remove-Item $copy -Recurse -Force }
[void](New-Item -ItemType Directory $copy)
foreach ($file in Get-ChildItem $keep -Recurse -File) {
    $to = Join-Path $copy ([IO.Path]::GetRelativePath($keep, $file.FullName))
    [void][IO.Directory]::CreateDirectory((Split-Path $to))
    try {
        $in = [IO.File]::Open($file.FullName, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
        try { $out = [IO.File]::Create($to); try { $in.CopyTo($out) } finally { $out.Dispose() } } finally { $in.Dispose() }
    } catch { Write-Host "not copied now: $($file.Name)" }
}
if ($ended) { Add-Content $env:GITHUB_ENV 'VISIT_ENDED=true' }
exit 0
