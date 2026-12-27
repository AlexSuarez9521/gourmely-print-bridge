# Compatible with 64-bit Windows PowerShell 5.1. No recursive removal.
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (![Environment]::Is64BitProcess) { throw 'Use x64 PowerShell' }
$homeDir = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GmlyVirtualProbe'
$service = 'GmlyVirtualProbe'
$exe = Join-Path $homeDir 'Probe.exe'
$record = Join-Path $homeDir 'queue.txt'
$journal = Join-Path $homeDir 'jobs.txt'
if (!(Test-Path -LiteralPath $homeDir)) {
    if (Get-Service -Name $service -ErrorAction SilentlyContinue) { throw 'No matching record' }
    Write-Output 'Already clean'
    return
}
foreach ($file in @((Get-Item -LiteralPath $homeDir -Force)) + @(Get-ChildItem -LiteralPath $homeDir -Force)) {
    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        ($file.FullName -notin $homeDir,$exe,$record,$journal)) { throw 'Unexpected probe files' }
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
$owned = @()
if (Test-Path -LiteralPath $journal) { $owned = [IO.File]::ReadAllLines($journal) }
$queue = Get-Printer | Where-Object Name -CEQ $id
$port = Get-PrinterPort | Where-Object Name -CEQ $id
if ($port -and $port.PrinterHostAddress -cne '127.0.0.1') { throw 'Unexpected port' }
Write-Host "cleanup service=absent queue=$([bool]$queue) port=$([bool]$port)"
if ($queue) {
    if (!$port -or $queue.PortName -cne $id -or $queue.Shared -or
        $queue.DriverName -cne 'Generic / Text Only') { throw 'Unexpected queue' }
    # Cancellation is restricted to this run's synthetic documents, never
    # anything on the read-only aliases or an unknown document.
    $jobs = @(Get-PrintJob -PrinterName $id)
    Write-Host "cleanup pending=$($jobs.Count) printerStatus=$($queue.PrinterStatus)"
    foreach ($job in $jobs) {
        Write-Host "pending id=$($job.ID) state=$($job.JobStatus)"
        if ($job.DocumentName -cnotmatch '^[0-9A-F]{32}-([1-9]|10)$' -or
            "$($job.ID) $($job.DocumentName)" -cnotin $owned) { throw 'Foreign document' }
    }
    foreach ($job in $jobs) {
        $current = Get-PrintJob -PrinterName $id | Where-Object ID -EQ $job.ID
        if (!$current) { continue }
        if ($current.DocumentName -cne $job.DocumentName) { throw 'Document changed' }
        $current | Remove-PrintJob -ErrorAction Stop
    }
    Remove-Printer -Name $id -ErrorAction Stop
}
# Deletion is asynchronous. Never remove a port while a queue still uses it.
for ($i=0; $i -lt 20; $i++) {
    $queues = @(Get-Printer)
    $present = [bool]($queues | Where-Object Name -CEQ $id)
    $users = @($queues | Where-Object PortName -CEQ $id).Count
    $port = Get-PrinterPort | Where-Object Name -CEQ $id
    if ($i -eq 0 -or $i -eq 19) {
        Write-Host "cleanup attempt=$i queue=$present port=$([bool]$port) users=$users"
    }
    if (!$present -and !$port) { break }
    if (!$present -and !$users -and $port) {
        if ($port.PrinterHostAddress -cne '127.0.0.1') { throw 'Port changed' }
        try { Remove-PrinterPort -Name $id -ErrorAction Stop }
        catch {
            if ($i -eq 0 -or $i -eq 19) {
                Write-Warning "port removal failed: $($_.FullyQualifiedErrorId) $($_.Exception.HResult)"
            }
        }
    }
    Start-Sleep -Milliseconds 500
}
if (Get-Printer | Where-Object Name -CEQ $id) { throw 'Virtual queue still present' }
if (Get-PrinterPort | Where-Object Name -CEQ $id) { throw 'Loopback port still present' }
[IO.File]::Delete($exe)
[IO.File]::Delete($journal)
[IO.File]::Delete($record)
[IO.Directory]::Delete($homeDir, $false)
Write-Output 'Probe, queue, port and working directory removed'
