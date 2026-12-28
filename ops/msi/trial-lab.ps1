# Disposable GitHub VM, Windows PowerShell 5.1. Not included in the operator kit.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($PSVersionTable.PSEdition -ne 'Desktop' -or $env:GITHUB_ACTIONS -cne 'true' -or
    $env:GITHUB_REPOSITORY -cne 'AlexSuarez9521/gourmely-print-bridge' -or
    $env:GITHUB_REF -cne 'refs/heads/lab/m649-combined' -or $env:GITHUB_EVENT_NAME -cne 'push' -or
    $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or $env:LAB_ENVIRONMENT -cne 'github-hosted' -or
    $env:RUNNER_OS -cne 'Windows') { throw 'Disposable hosted Windows runner required' }

$root='C:\Program Files\GourmelyPrint Trial'
$seed=Join-Path $env:RUNNER_TEMP 'kit with spaces'
New-Item -ItemType Directory -Path $seed | Out-Null
$files = @('channel.ps1','clock.ps1','desktop.ps1','flow.ps1','history.ps1','kit.ps1','legacy-image.sha256','legacy.msi','return.ps1','service.msi','stage.ps1','trial.ps1')
# Bind the image installed from the original legacy.msi in the previous step.
$exe=Join-Path $env:ProgramFiles 'GourmelyPrint Bridge\print-bridge.exe'
$legacyHash=(Get-FileHash (Join-Path $env:RUNNER_TEMP 'legacy.msi')).Hash
"$legacyHash $((Get-FileHash $exe).Hash)" | Set-Content (Join-Path $env:RUNNER_TEMP 'legacy-image.sha256') -Encoding ascii
$hashes=foreach ($file in $files) {
    $src=if ($file -in @('legacy.msi','service.msi','legacy-image.sha256')) { $env:RUNNER_TEMP } else { "$PSScriptRoot\..\trial" }
    Copy-Item -LiteralPath (Join-Path $src $file) -Destination $seed
    $hash=(Get-FileHash -LiteralPath (Join-Path $seed $file)).Hash
    if ($file -like '*.ps1') { Write-Host "Kit SHA256 $file $hash" }
    $hash
}
$sha=[Security.Cryptography.SHA256]::Create()
try { $KitHash=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes(($hashes -join '')))).Replace('-','') }
finally { $sha.Dispose() }
& "$seed\stage.ps1" -KitHash $KitHash
. "$root\kit.ps1"
. "$root\desktop.ps1"
. "$root\history.ps1"
. "$root\channel.ps1"
. "$root\clock.ps1"
Assert-TrialKit $KitHash
Assert-PreviousRestored
if ((Get-TrialEdition) -ne 'legacy' -or (Get-LegacyProcesses) -or (Get-LegacyListeners)) { throw 'Expected stopped 0.1.9' }
# This VM has no eligible cashier session. The real entry point must refuse
# before arming a clock. Do not add a test bypass to the operator scripts.
$refused=$false
try { & "$root\trial.ps1" -Step Install -KitHash $KitHash -CheckedClosedAndIdle }
catch { $refused=$_.Exception.Message -like 'Trial stopped: Trial desktop identity*' }
if (!$refused -or (Test-TrialMark 'plan.json')) { throw 'Missing desktop refusal not proved' }
Write-Host 'Real trial.ps1 refused a stopped desktop. Interactive cutover is NOT tested.'
$receiver=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$receiver.Start()
$armed=$false
try {
    $port='M649-Trial-Loopback'
    $driver='Generic / Text Only'
    if (Get-Printer | Where-Object { $_.Name -in @('CAJA','cocina') }) { throw 'Expected unused queue names' }
    Add-PrinterPort -Name $port -PrinterHostAddress 127.0.0.1 -PortNumber $receiver.LocalEndpoint.Port
    Add-Printer -Name 'CAJA' -DriverName $driver -PortName $port
    Add-Printer -Name 'cocina' -DriverName $driver -PortName 'FILE:'
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $img=Get-LegacyHash
    Assert-ReturnImage $img
    $id=[guid]::NewGuid()
    Save-TrialHistory
    # The hosted fixture has no real account, relay or terminal. Drive the
    # machine boundary directly, never pretend a cashier was signed in.
    $deadline=[datetime]::UtcNow.AddSeconds(130)
    Save-TrialPlan ([pscustomobject]@{
        Id=$id.ToString('D'); Desktop=@{Sid=$sid;ProcessId=0;Hash=$img}
        Boot='1'; Deadline=[string]$deadline.Ticks
    })
    Start-ReturnClock
    $armed=$true
    Assert-TrialHistory -Restored -Unchanged
    Invoke-TrialMsi install
    Assert-PreviousCashier $sid
    $health=$null
    for ($i=0; $i -lt 20; $i++) {
        try { $health=Get-TrialHealth; break } catch { Start-Sleep -Milliseconds 500 }
    }
    if (!$health -or !$health.Paired -or !$health.HistoryOk -or $health.Connected -or !(Test-TrialQueues)) {
        throw 'Synthetic service, offline relay or queue opening not proved'
    }
    Assert-TrialHistory
    $virtual=Get-CimInstance Win32_Printer -Filter "Name='CAJA'"
    $binding=Get-PrinterPort -Name $port
    if ($virtual.PortName -ne $port -or $virtual.Shared -or $virtual.DriverName -ne $driver -or
        $binding.PrinterHostAddress -ne '127.0.0.1' -or $binding.PortNumber -ne $receiver.LocalEndpoint.Port -or
        $receiver.Pending() -or $deadline -lt [datetime]::UtcNow.AddSeconds(45)) { throw 'Unsafe virtual fixture' }
    if (!(Send-TrialPaper -Number 1 -TrialId $id)) { throw 'Synthetic WSS acknowledgement missing' }
    $accept=$receiver.AcceptTcpClientAsync()
    if (!$accept.Wait(25000)) { throw 'Missing virtual RAW output' }
    $client=$accept.Result
    try {
        $client.ReceiveTimeout=10000
        $stream=[IO.MemoryStream]::new()
        $client.GetStream().CopyTo($stream)
        $expected=[char]27 + '@PRUEBA - NO PREPARAR 1' + ("`n"*4) + [char]29 + 'V' + [char]1
        if ([Text.Encoding]::ASCII.GetString($stream.ToArray()) -cne $expected) { throw 'Unexpected RAW bytes' }
    } finally { $client.Dispose() }
    Start-Sleep -Seconds 5
    if ($receiver.Pending() -or (Get-PrintJob -PrinterName CAJA) -or (Get-PrintJob -PrinterName cocina)) {
        throw 'Extra output or queue not empty'
    }
    Write-Host 'One numbered WSS ticket reached only the disposable loopback. Waiting for the SYSTEM clock.'
    while ([datetime]::UtcNow -lt $deadline.AddMinutes(3) -and !(Test-TrialMark 'machine-restored')) {
        Start-Sleep -Seconds 3
    }
    if (!(Test-TrialMark 'machine-restored') -or [datetime]::UtcNow -lt $deadline -or
        (Get-TrialEdition) -ne 'legacy' -or (Get-LegacyHash) -ne $img -or $receiver.Pending()) {
        throw 'Unattended return not proved'
    }
    Assert-TrialHistory -Restored
    Assert-PreviousRestored
    Write-Host "Offline timer returned the MSI and identity. Seconds past deadline: $([int]([datetime]::UtcNow-$deadline).TotalSeconds)"
    Write-Host 'No physical print, real restart, cashier login, production connectivity or Windows version matrix proved.'
} finally {
    $receiver.Stop()
    # Disposable VM only. No desktop sign-in is available here.
    if ($armed) { Stop-ReturnClock }
}
