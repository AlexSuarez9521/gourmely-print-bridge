#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Assert-Hosted {
    if (!$IsWindows -or ![Environment]::Is64BitProcess -or
        $env:GITHUB_ACTIONS -cne 'true' -or $env:GITHUB_EVENT_NAME -cne 'push' -or
        $env:LAB_ENVIRONMENT -cne 'github-hosted' -or $env:RUNNER_OS -cne 'Windows' -or
        $env:GITHUB_REPOSITORY -cne 'AlexSuarez9521/gourmely-print-bridge' -or
        $env:GITHUB_REF -cne 'refs/heads/lab/m355-notices' -or
        $env:GITHUB_WORKFLOW_REF -cne "$env:GITHUB_REPOSITORY/.github/workflows/job-notices.yml@$env:GITHUB_REF") {
        throw 'Disposable job-notices runner only'
    }
}
Assert-Hosted
Add-Type -Path (Join-Path $PSScriptRoot 'NoticeLab.cs')
$driver = 'Generic / Text Only'
if (!(Get-PrinterDriver | Where-Object Name -CEQ $driver)) { Add-PrinterDriver -Name $driver }

function Assert-Loopback($lab) {
    $name = $lab.Name
    $q = Get-Printer -Name $name
    $p = Get-CimInstance Win32_TCPIPPrinterPort -Filter "Name='$name'"
    if (!$p -or $p.HostAddress -cne '127.0.0.1' -or $p.Protocol -ne 1 -or
        $p.PortNumber -ne $lab.Port -or $q.Shared -or
        ![NoticeLab]::Safe($name, $q.Name, $q.PortName, $q.DriverName)) { throw 'Not an isolated RAW queue' }
}

function Remove-OwnedDocument($lab) {
    $name = $lab.Name
    for ($attempt=0; $attempt -le 50; $attempt++) {
        $jobs = @(Get-PrintJob -PrinterName $name)
        if (!$jobs.Count) {
            Write-Host "drain id=$($lab.Row.Id) remaining=0 checks=$($attempt + 1)"
            return
        }
        if ($jobs.Count -ne 1 -or !$lab.Row.Id -or $jobs[0].ID -ne $lab.Row.Id -or
            $jobs[0].DocumentName -cne $name) { throw 'Unowned document; refusing cleanup' }
        if ($attempt -eq 0) {
            Write-Host "drain id=$($lab.Row.Id) initial=$($jobs[0].JobStatus)"
            Remove-PrintJob -PrinterName $name -ID $lab.Row.Id
        }
        if ($attempt -lt 50) { Start-Sleep -Milliseconds 200 }
    }
    throw "Queue still busy id=$($lab.Row.Id) status=$($jobs[0].JobStatus)"
}

$restart = [Func[bool]]{
    Assert-Hosted
    $before = (Get-CimInstance Win32_Service -Filter "Name='Spooler'").ProcessId
    if (!$before) { throw 'No active spooler' }
    Restart-Service -Name Spooler -ErrorAction Stop
    $after = (Get-CimInstance Win32_Service -Filter "Name='Spooler'").ProcessId
    if (!$after -or $before -eq $after) { throw 'No process change' }
    return $true
}
$incomplete = $false
$labs = @()
foreach ($case in 'cancel-paused','cancel-transfer','drop-transfer','pause-resume','discard','restart') {
    $name = 'GmlyNotice' + [guid]::NewGuid().ToString('N')
    $row = [NoticeLab]::new()
    $lab = @{ Name=$name; Port=0; Created=$false; PortCreated=$false; Row=$row }
    $labs += $lab
    $sink = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $ok = $false
    try {
        if ((Get-Printer | Where-Object Name -CEQ $name) -or
            (Get-PrinterPort | Where-Object Name -CEQ $name)) { throw 'Occupied fixture' }
        $sink.ExclusiveAddressUse = $true
        $sink.Start()
        $lab.Port = $sink.LocalEndpoint.Port
        Add-PrinterPort -Name $name -PrinterHostAddress '127.0.0.1' -PortNumber $lab.Port
        $lab.PortCreated = $true
        Add-Printer -Name $name -DriverName $driver -PortName $name
        $lab.Created = $true
        Assert-Loopback $lab
        $row.Run($case, $name, $sink, $restart)
        $row.Removed = @(Get-PrintJob -PrinterName $name).Count -eq 0
        $ok = $row.Exercised($case)
    } catch {
        Write-Warning "case=$case failed line=$($_.InvocationInfo.ScriptLineNumber) type=$($_.Exception.GetType().Name) detail=$($_.Exception.GetBaseException().Message)"
    } finally {
        Write-Host "result case=$case exercised=$ok $($row.Report())"
        if (!$ok) { $incomplete = $true }
        $sink.Stop()
    }
}

# Keep the observations even if this image refuses Remove-PrinterPort.
$cleanupFailed = $false
foreach ($lab in $labs) {
    $name = $lab.Name
    try {
        if ($lab.Created) {
            Assert-Loopback $lab
            Remove-OwnedDocument $lab
            Assert-Loopback $lab
            Remove-Printer -Name $name
            if (Get-Printer | Where-Object Name -CEQ $name) { throw 'Queue still present' }
        }
        if ($lab.PortCreated) {
            $p = Get-CimInstance Win32_TCPIPPrinterPort -Filter "Name='$name'"
            if (!$p -or $p.HostAddress -cne '127.0.0.1' -or $p.PortNumber -ne $lab.Port -or
                (Get-Printer | Where-Object PortName -CEQ $name)) { throw 'Port changed or in use' }
            Remove-PrinterPort -Name $name
            if (Get-PrinterPort | Where-Object Name -CEQ $name) { throw 'Port still present' }
        }
    } catch {
        $cleanupFailed = $true
        Write-Warning "cleanup failed line=$($_.InvocationInfo.ScriptLineNumber) code=$($_.Exception.HResult) detail=$($_.Exception.Message)"
    }
}
Write-Host "incomplete=$incomplete cleanup_failed=$cleanupFailed"
if ($incomplete -or $cleanupFailed) { throw 'Incomplete observations or cleanup; inspect the six result rows' }
