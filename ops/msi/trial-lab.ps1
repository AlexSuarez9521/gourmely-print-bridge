# Disposable GitHub VM, Windows PowerShell 5.1. Not included in the operator kit.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($PSVersionTable.PSEdition -ne 'Desktop' -or $env:GITHUB_ACTIONS -cne 'true' -or
    $env:GITHUB_REPOSITORY -cne 'AlexSuarez9521/gourmely-print-bridge' -or
    $env:GITHUB_REF -cnotin @('refs/heads/lab/m649-combined', 'refs/heads/lab/m649-scripts', 'refs/heads/main') -or $env:GITHUB_EVENT_NAME -cne 'push' -or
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
# Read back the scheduler's actual representation, but never start the task.
# Only this hosted fixture uses the runner identity, not a cashier session.
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
$account=[pscustomobject]@{Sid=$identity.User.Value;Account=$identity.Name}
$probe="GourmelyPrint-Readback-$([guid]::NewGuid().ToString('N'))"
New-TrialDesktopTask $probe $account $exe
try {
    $entry=Get-OwnedLaunch $probe $account $exe
    $info=Get-ScheduledTaskInfo -TaskName $probe -TaskPath '\'
    $form=if ($entry.Principal.UserId -eq $account.Sid) { 'sid' } elseif ($entry.Principal.UserId -eq $account.Account) { 'qualified' } else { 'translated' }
    Write-Host "Interactive readback: identity=$form state=$($entry.State) result=$($info.LastTaskResult)"
    if ($entry.State -ne 'Ready' -or $info.LastTaskResult -ne 0x41303 -or
        $info.LastRunTime -ge [datetime]'2000-01-01') { throw 'Unexpected never-run evidence' }
    # Script scope isolates all test doubles; the real task is never started.
    & "$PSScriptRoot/../../tests/trial-desktop.ps1" -Readback $entry -Info $info -Account $account
} finally {
    Unregister-ScheduledTask -TaskPath '\' -TaskName $probe -Confirm:$false -ErrorAction Stop
}
if (Get-OwnedLaunch $probe $account $exe) { throw 'Readback task retained' }
# VM-only. Held queues must point at this process's disposable listener.
# Pause before submitting; do not cancel, resume or discard any job.
function Add-HeldFixture([ValidateSet('M649-Old','M649-Old2','CAJA')]$Name) {
    $target = @(Get-CimInstance Win32_Printer -Filter "Name='$Name'")
    $endpoint = Get-PrinterPort -Name $port
    if ($target.Count -ne 1 -or $target[0].Shared -or $target[0].PortName -ne $port -or
        $target[0].DriverName -ne $driver -or $endpoint.PrinterHostAddress -ne '127.0.0.1' -or
        $endpoint.PortNumber -ne $receiver.LocalEndpoint.Port -or (Get-PrintJob -PrinterName $Name)) {
        throw 'Unverified held fixture'
    }
    if ((Invoke-CimMethod -InputObject $target[0] -MethodName Pause).ReturnValue -ne 0) {
        throw 'Failed to pause virtual queue'
    }
    $label = if ($Name -eq 'CAJA') { 'PRUEBA - NO PREPARAR 1' } else { 'PREEXISTING LAB FIXTURE' }
    $label | Out-Printer -Name $Name
    $rows = @(Get-PrintJob -PrinterName $Name)
    if ($rows.Count -ne 1 -or $receiver.Pending()) { throw 'Virtual job not held' }
    [pscustomobject]@{Queue=$Name;Id=$rows[0].Id;Submitted=$rows[0].SubmittedTime.ToUniversalTime().Ticks}
}
function Assert-HeldFixture($fixture) {
    $jobs = @(Get-PrintJob -PrinterName $fixture.Queue)
    if ($jobs.Count -ne 1 -or $jobs[0].Id -ne $fixture.Id -or
        $jobs[0].SubmittedTime.ToUniversalTime().Ticks -ne $fixture.Submitted) { throw 'Fixture changed' }
}

$receiver=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$receiver.Start()
$armed=$false
try {
    $port='M649-Trial-Loopback'
    $driver='Generic / Text Only'
    if (Get-Printer | Where-Object { $_.Name -in @('CAJA','cocina','M649-Old','M649-Old2') }) { throw 'Expected unused queue names' }
    Add-PrinterPort -Name $port -PrinterHostAddress 127.0.0.1 -PortNumber $receiver.LocalEndpoint.Port
    Add-Printer -Name 'CAJA' -DriverName $driver -PortName $port
    Add-Printer -Name 'cocina' -DriverName $driver -PortName 'FILE:'
    Add-Printer -Name 'M649-Old' -DriverName $driver -PortName $port
    Add-Printer -Name 'M649-Old2' -DriverName $driver -PortName $port
    $old = Add-HeldFixture 'M649-Old'
    $old2 = Add-HeldFixture 'M649-Old2'
    $baseline = @(Get-TrialQueueBaseline)
    if ($baseline.Count -ne 2 -or $old.Queue -notin $baseline.Queue -or $old2.Queue -notin $baseline.Queue) { throw 'Old job not captured' }
    Assert-LegacyIdle $baseline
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
        Jobs=$baseline
        Boot='1'; Deadline=[string]$deadline.Ticks
    })
    Assert-LegacyIdle (Read-TrialPlan).Jobs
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
    Assert-LegacyIdle (Read-TrialPlan).Jobs
    Set-TrialMark 'paper1-start'
    if (!(Send-TrialPaper -Number 1 -TrialId $id)) { throw 'Synthetic WSS acknowledgement missing' }
    $accept=$receiver.AcceptTcpClientAsync()
    if (!$accept.Wait(25000)) { throw 'Missing virtual RAW output' }
    $client=$accept.Result
    try {
        $client.ReceiveTimeout=10000
        $stream=[IO.MemoryStream]::new()
        $client.GetStream().CopyTo($stream)
        $expected=[char]27 + '@PRUEBA - NO PREPARAR 1' + ("`n"*8) + [char]29 + 'V' + [char]1
        if ([Text.Encoding]::ASCII.GetString($stream.ToArray()) -cne $expected) { throw 'Unexpected RAW bytes' }
    } finally { $client.Dispose() }
    Start-Sleep -Seconds 5
    if ($receiver.Pending() -or (Get-PrintJob -PrinterName CAJA) -or (Get-PrintJob -PrinterName cocina)) {
        throw 'Extra output or queue not empty'
    }
    Write-Host 'One numbered WSS ticket reached only the disposable loopback. Waiting for the SYSTEM clock.'
    # The real virtual WSS delivery above is complete. Model a stuck copy in
    # the spooler without a second submission to the service.
    $blocked = Add-HeldFixture 'CAJA'
    $rejected = $false
    try { Assert-LegacyIdle $baseline } catch { $rejected = $_.Exception.Message -eq 'Active queue not idle' }
    if (!$rejected) { throw 'Held active job did not block the next step' }
    while ([datetime]::UtcNow -lt $deadline.AddMinutes(3) -and !(Test-TrialMark 'machine-restored')) {
        Start-Sleep -Seconds 3
    }
    if (!(Test-TrialMark 'machine-restored') -or [datetime]::UtcNow -lt $deadline -or
        (Get-TrialEdition) -ne 'legacy' -or (Get-LegacyHash) -ne $img -or $receiver.Pending()) {
        throw 'Unattended return not proved'
    }
    if (!(Test-TrialMark 'paper1-unconfirmed')) { throw 'Missing stuck paper warning' }
    $trace=Join-Path $root 'return.log'
    Assert-PrivatePath $trace
    if (!(Select-String -LiteralPath $trace -SimpleMatch 'machine line=0 hr=0' -Quiet)) { throw 'No protected machine return evidence' }
    Assert-HeldFixture $old
    Assert-HeldFixture $old2
    Assert-HeldFixture $blocked
    Write-Host 'Old and paused CAJA jobs unchanged; return won and reported unconfirmed paper.'
    Assert-TrialHistory -Restored
    Assert-PreviousRestored
    Write-Host "Offline timer returned the MSI and identity. Seconds past deadline: $([int]([datetime]::UtcNow-$deadline).TotalSeconds)"
    Write-Host 'No physical print, real restart, cashier login, production connectivity or Windows version matrix proved.'
} finally {
    $receiver.Stop()
    # Disposable VM only. No desktop sign-in is available here.
    if ($armed) { Stop-ReturnClock }
}
