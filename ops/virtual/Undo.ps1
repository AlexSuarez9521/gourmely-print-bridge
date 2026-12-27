# Compatible with 64-bit Windows PowerShell 5.1. No recursive removal.
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (![Environment]::Is64BitProcess) { throw 'Use x64 PowerShell' }
$homeDir = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GmlyVirtualProbe'
$service = 'GmlyVirtualProbe'
$exe = Join-Path $homeDir 'Probe.exe'
$record = Join-Path $homeDir 'queue.txt'
if (!(Test-Path -LiteralPath $homeDir)) {
    if (Get-Service -Name $service -ErrorAction SilentlyContinue) { throw 'No matching record' }
    Write-Output 'Already clean'
    return
}
foreach ($file in @((Get-Item -LiteralPath $homeDir -Force)) + @(Get-ChildItem -LiteralPath $homeDir -Force)) {
    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        ($file.FullName -notin $homeDir,$exe,$record)) { throw 'Unexpected probe files' }
}
$id = [IO.File]::ReadAllText($record)
if ($id -cnotmatch '\AGmlyVirtual[0-9a-f]{32}\z') { throw 'Invalid queue record' }
$svc = Get-CimInstance Win32_Service -Filter "Name='$service'"
if ($svc) {
    if ($svc.PathName -cne ('"' + $exe + '"') -or $svc.StartName -ine 'NT AUTHORITY\LocalService') {
        throw 'Unexpected service binding'
    }
    if ($svc.State -ne 'Stopped') { Stop-Service -Name $service }
    & sc.exe delete $service | Out-Null
    if ($LASTEXITCODE) { throw 'Cannot delete probe' }
    for ($i=0; $i -lt 40 -and (Get-CimInstance Win32_Service -Filter "Name='$service'"); $i++) {
        Start-Sleep -Milliseconds 250
    }
    if (Get-CimInstance Win32_Service -Filter "Name='$service'") { throw 'Probe still present' }
}
$queue = Get-Printer | Where-Object Name -CEQ $id
$port = Get-PrinterPort | Where-Object Name -CEQ $id
if ($port -and $port.PrinterHostAddress -cne '127.0.0.1') { throw 'Unexpected port' }
if ($queue) {
    if (!$port -or $queue.PortName -cne $id -or $queue.Shared -or
        $queue.DriverName -cne 'Generic / Text Only') { throw 'Unexpected queue' }
    Remove-Printer -Name $id
}
if ($port) {
    for ($i=0; $i -lt 20; $i++) {
        if (!(Get-PrinterPort | Where-Object Name -CEQ $id)) { break }
        try { Remove-PrinterPort -Name $id -ErrorAction Stop; break }
        catch { Start-Sleep -Milliseconds 500 }
    }
}
if ((Get-Printer | Where-Object Name -CEQ $id) -or (Get-PrinterPort | Where-Object Name -CEQ $id)) {
    throw 'Lab queue or port still present'
}
[IO.File]::Delete($exe)
[IO.File]::Delete($record)
[IO.Directory]::Delete($homeDir, $false)
Write-Output 'Probe, queue, port and working directory removed'
