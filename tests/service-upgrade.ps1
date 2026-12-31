$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/msi/checks.ps1"
. "$PSScriptRoot/../ops/msi/upgrade.ps1"
$thisVersion, $nextVersion = '0.2.0', '0.2.1'
function Reject($call) { try { & $call } catch { return }; throw "Accepted at $($MyInvocation.ScriptLineNumber)" }
$good=@'
Fin de la accion 12:00:00: RemoveExistingProducts. Valor devuelto 1.
MSI (s) (50:88) [12:00:01:000]: Executing op: ActionStart(Name=WixFailWhenDeferred,,)
CustomAction WixFailWhenDeferred returned actual error code 1603 (note: fixture)
Fin de la accion 12:00:02: InstallFinalize. Valor devuelto 3.
'@
Assert-LateFailure 1603 $good
$viewerLog = 'Action ended 19:33:01: CheckServiceIdle. Return value 3.'
$policyFailure = $viewerLog.Replace('CheckServiceIdle','LaunchConditions')
$policyLog = "Product: Fixture -- Se requiere Windows de 64 bits con reversión habilitada.`n$policyFailure"
Assert-EarlyFailure 1603 $policyLog LaunchConditions
Reject { Assert-EarlyFailure 0 $policyLog LaunchConditions }
Reject { Assert-EarlyFailure 1603 $policyFailure LaunchConditions }
Reject { Assert-EarlyFailure 1603 $viewerLog LaunchConditions }
Reject { Assert-EarlyFailure 1603 ($good + "`n" + $policyLog) LaunchConditions }
Reject { Assert-EarlyFailure 1603 $policyLog CheckServiceIdle }
& {
    $fixture = @{ supervisor=42; engine=43; health=0; changed='' }
    function Service { @{ProcessId=$fixture.supervisor} }
    function Get-TrialOwner { $fixture.engine }
    function Transaction($package, [switch]$NoRollback) {
        if (!$NoRollback -or $package -ne 'next') { throw 'Expected disabled rollback' }
        if ($fixture.changed) { $fixture[$fixture.changed]++ }
    }
    function Healthy { $fixture.health++ }
    Assert-RollbackRefusal $true
    if ($fixture.health -ne 1) { throw 'Skipped original service health' }
    foreach ($field in 'supervisor','engine') {
        $fixture.changed = $field
        Reject { Assert-RollbackRefusal $false }
    }
}
Assert-EarlyFailure 1603 $viewerLog
Reject { Assert-EarlyFailure 0 $viewerLog }
Reject { Assert-EarlyFailure 1603 $good }
Reject { Assert-EarlyFailure 1603 ($good + "`n" + $viewerLog) }
Reject { Assert-EarlyFailure 1603 ($viewerLog.Replace('CheckServiceIdle','BlockBusy')) }
Reject { Assert-EarlyFailure 1603 ("Action ended 19:33:00: StopServices. Return value 1.`n" + $viewerLog) }
Reject { Assert-LateFailure 0 $good }
Reject { Assert-LateFailure 1603 ("CustomAction WixFailWhenDeferred returned actual error code 1603`n" +
    $good.Replace('CustomAction WixFailWhenDeferred','CustomAction Transfer')) }
Reject { Assert-LateFailure 1603 'Error 1603. WIXFAILWHENDEFERRED=1' }
Reject { Assert-LateFailure 1603 ($good.Replace('RemoveExistingProducts','AppSearch')) }
Reject { Assert-LateFailure 1603 ($good.Replace('CustomAction WixFailWhenDeferred','CustomAction Transfer')) }
Reject { Assert-LateFailure 1603 ($good.Replace('devuelto 1','devuelto 3')) }
$baseline=[ordered]@{image='exe';settings='json';acl='service';principal='original';fresh='';files='ledger';updateId='dir-id';updateAcl='service';updateFiles='slots'}
Assert-UpgradeSnapshot $baseline $baseline
foreach ($field in $baseline.Keys) {
    $changed=[ordered]@{} + $baseline
    $changed[$field]='changed'
    Reject { Assert-UpgradeSnapshot $baseline $changed }
}
# Use real streams and the real snapshot; only supply inert registration
# and permissions. Unix does not enforce the Windows sharing contract.
function Test-LiveLedgers {
    $data = Join-Path ([IO.Path]::GetTempPath()) ("live ledger " + [guid]::NewGuid())
    $updates = Join-Path $data 'updates'
    $checkpoint = 'fixture'
    $exe = $config = Join-Path $data 'fixture'
    $check = @{ stream=$null; during=$false; replace=0 }
    function Previous { 'owner' }
    function AclSnapshot { 'unchanged' }
    function Get-Acl($LiteralPath) { @{ Sddl='original' } }
    function Get-Item($Path) {
        if ($Path -ne $checkpoint) { throw 'Unexpected registration' }
        [pscustomobject]@{} | Add-Member ScriptMethod GetValue { param($key) $key } -PassThru
    }
    function Get-FileHash($LiteralPath, $InputStream, $Algorithm='SHA256') {
        if ($null -eq $InputStream) {
            if (!$IsWindows -and $LiteralPath -like '*.jsonl') { throw 'Path hash conflicts with the open writer (simulated)' }
            return Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath
        }
        if ($InputStream.CanWrite) { throw 'Reader acquired write access' }
        if ($InputStream.Name -ne $check.target) {
            return Microsoft.PowerShell.Utility\Get-FileHash -InputStream $InputStream -Algorithm $Algorithm
        }
        $check.stream = $InputStream
        $result = Microsoft.PowerShell.Utility\Get-FileHash -InputStream $InputStream -Algorithm $Algorithm
        if ($check.during) { $writer.WriteByte(98); $writer.Flush() }
        if ($check.replace -gt 0 -and (--$check.replace) -eq 0) {
            [IO.File]::WriteAllText("$path.new", $check.content)
            [IO.File]::SetLastWriteTimeUtc("$path.new", $check.stamp)
            [IO.File]::Move($path, "$path.$($check.content)")
            [IO.File]::Move("$path.new", $path)
        }
        return $result
    }
    [void][IO.Directory]::CreateDirectory($updates)
    [IO.File]::WriteAllText($exe, 'fixture')
    try {
        Reject { Get-UpgradeSnapshot }
        foreach ($name in 'local-print-intents.jsonl','print-jobs.jsonl') {
            if ($name -eq 'print-jobs.jsonl') {
                [IO.File]::WriteAllText((Join-Path $data 'local-print-intents.jsonl'), 'stable')
            }
            $path = Join-Path $data $name
            $check.target = $path
            $writer = [IO.File]::Open($path,'CreateNew','ReadWrite',[IO.FileShare]'ReadWrite,Delete')
            try {
                if ($IsWindows) {
                    try {
                        $legacy = [IO.File]::OpenRead($path)
                        $legacy.Dispose()
                        throw 'Expected Windows sharing violation'
                    } catch [IO.IOException] {
                        if (($_.Exception.GetBaseException().HResult -band 65535) -ne 32) { throw }
                    }
                }
                $before = Get-UpgradeSnapshot
                $empty = 'E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855'
                if (($before.files -split '\|')[-1] -cne ($name + ':' + $empty + ':original') -or $check.stream.CanRead) {
                    throw 'Empty ledger evidence missing or reader not closed'
                }
                $writer.WriteByte(97)
                $writer.Flush()
                $after = Get-UpgradeSnapshot
                Reject { Assert-UpgradeSnapshot $before $after }
                Assert-UpgradeSnapshot $after (Get-UpgradeSnapshot)
                $check.during = $true
                Reject { Get-UpgradeSnapshot }
                if ($check.stream.CanRead -or $writer.Length -ne 2) { throw 'Unstable reader or writer' }
                $check.during = $false
                foreach ($pass in 1,2) {
                    $check.content = if ($pass -eq 1) { 'cd' } else { 'ef' }
                    $check.stamp = [datetime]::UtcNow.AddDays(-$pass)
                    $check.replace = $pass
                    Reject { Get-UpgradeSnapshot }
                    if ($check.replace -or $check.stream.CanRead -or [IO.File]::ReadAllText($path) -cne $check.content) {
                        throw 'Replacement was blocked or not exercised'
                    }
                }
            } finally { $writer.Dispose() }
            [IO.File]::Delete($path)
        }
        Write-Host "Live ledger snapshots passed; Windows sharing control=$IsWindows"
    } finally { [IO.Directory]::Delete($data, $true) }
}
Test-LiveLedgers

# Exercise the real record reader against inert files. No SCM or process access.
function Test-PairedHeartbeat {
    $updates = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($updates)
    $path = Join-Path $updates 'update.json'
    $start = [DateTimeOffset]::UtcNow.AddSeconds(-3)
    $epoch = $start.ToUnixTimeSeconds()
    $valid = '{"feed":null,"active":null,"previous":null,"blocked_through":null,"last_alive":' + $epoch + '}'
    $manager = [pscustomobject]@{ Id=72; StartTime=$start.UtcDateTime; HasExited=$false }
    $worker = [pscustomobject]@{ Id=73; HasExited=$false }
    $state = @{ waits=0; publish=$false; owner=73; service=72 }
    function Get-Process($Id) {
        if ($Id -ne 72) { throw 'Unexpected supervisor' }
        $manager
    }
    function Service { [pscustomobject]@{ ProcessId=$state.service; State='Running' } }
    function Get-TrialOwner { $state.owner }
    function Start-Sleep($Milliseconds) {
        $state.waits++
        if ($state.publish -and $state.waits -eq 2) { [IO.File]::WriteAllText($path, $valid) }
    }
    function Check-Failure([string]$Expected) {
        try { Wait-PairedHeartbeat 72 $worker }
        catch {
            if ($_.Exception.Message -cnotlike $Expected) { throw }
            return
        }
        throw "Probe accepted invalid evidence: $Expected"
    }
    try {
        Check-Failure 'No fresh paired heartbeat: missing'
        if ($state.waits -le 0 -or $state.waits -gt 120) { throw 'Missing bounded wait' }
        $state.waits = 0
        $state.publish = $true
        Wait-PairedHeartbeat 72 $worker
        if ($state.waits -ne 2) { throw 'Delayed initial heartbeat not observed' }
        $state.publish = $false
        # A prior run can have a matching whole second but an older file.
        [IO.File]::SetLastWriteTimeUtc($path, $start.UtcDateTime.AddMilliseconds(-10))
        Check-Failure 'No fresh paired heartbeat: stale'
        [IO.File]::WriteAllText($path, $valid.Replace("$epoch", '1'))
        Check-Failure 'No fresh paired heartbeat: stale'
        foreach ($bad in '{', '[]', '{}', $valid.Replace("$epoch", '"1"'),
            $valid.Replace("$epoch", '9999999999'), $valid.Replace('"feed":null', '"feed":[2,"foreign"]'),
            $valid.Replace('"feed"', '"last_alive"')) {
            [IO.File]::WriteAllText($path, $bad)
            Check-Failure 'Invalid paired heartbeat'
        }
        [IO.File]::WriteAllText($path, $valid)
        $state.owner = 74
        Check-Failure 'Paired service changed during heartbeat proof'
        $state.owner = 73
        $state.service = 75
        Check-Failure 'Paired service changed during heartbeat proof'
        $state.service = 72
        $worker.HasExited = $true
        Check-Failure 'Paired service changed during heartbeat proof'
        $worker.HasExited = $false
        $manager.HasExited = $true
        Check-Failure 'Paired service changed during heartbeat proof'
    } finally {
        [IO.File]::Delete($path)
        [IO.Directory]::Delete($updates)
    }
}
Test-PairedHeartbeat

# Run the real probe with a simulated service. A lab-assisted recovery is a failure
# even if the resulting service would pass every other health check.
function Test-Rollback([bool]$Paired, [string]$RestoredState) {
    $sid = 'station'
    $fixture = @{ starts=0; state='Running'; next=0; checks=0; snapshots=0; pid=42; refused=0; policy=0; quiet=0 }
    function Stop-ProbeService { throw 'Service stopped before a transaction' }
    function Assert-RollbackRefusal($Paired) { $fixture.policy++ }
    function Assert-QuietStart($Paired) { if (!$Paired) { throw 'Quiet start belongs to a paired station' }; $fixture.quiet++ }
    function Assert-ViewerRefusal($Paired) {
        if ((Service).State -ne 'Running') { throw 'Refusal started with a stopped service' }
        $fixture.refused++
    }
    function Get-ServiceProduct { if ($fixture.next) { 'new' } else { 'old' } }
    function Get-UpgradeSnapshot {
        $fixture.snapshots++
        $copy = [ordered]@{} + $baseline
        if ($Paired) { $copy.principal = $sid }
        else { $copy.fresh = 'folder'; $copy.principal = '' }
        $copy
    }
    function Transaction($package, [switch]$InjectFailure, [switch]$Remove) {
        if ($package -ne 'next' -or $fixture.state -ne 'Running') { throw 'Pre-stop or wrong package' }
        $fixture.pid++
        if ($InjectFailure) { $fixture.state = $RestoredState; return }
        if (!$Remove) { $fixture.next++; $fixture.state = 'Running' }
    }
    function Assert-Version($Version) { if ($Version -ne '0.2.0') { throw 'Wrong original version' } }
    function Service { @{ State=$fixture.state; ProcessId=$fixture.pid } }
    function Start-Service { $fixture.starts++; $fixture.state = 'Running' }
    function Healthy($Version, $IsPaired, $Registration='0.2.0') {
        $want = if ($fixture.next) { '0.2.1' } else { '0.2.0' }
        if ($fixture.state -notin 'Running','Start Pending' -or $IsPaired -ne $Paired -or
            $Version -ne '0.2.0' -or $Registration -ne $want) { throw 'Wrong health check' }
        $fixture.state = 'Running'
        $fixture.checks++
    }
    function Assert-Absent {}
    function Test-Path { $false }
    try { Invoke-UpgradeProbe $Paired }
    catch {
        if ($RestoredState -ne 'Stopped' -or $_.Exception.Message -cne 'Rollback did not start the original service' -or
            $fixture.starts -or $fixture.next -or $fixture.checks) { throw }
        return
    }
    if ($fixture.starts -or $RestoredState -eq 'Stopped') { throw 'Accepted lab-assisted rollback' }
    if ($fixture.policy -ne 1 -or $fixture.refused -ne 1 -or $fixture.quiet -ne [int]$Paired -or $fixture.next -ne 1 -or $fixture.checks -ne 2 -or $fixture.snapshots -ne 3) { throw 'Skipped upgrade proof' }
}
foreach ($pairedCase in $false,$true) {
    foreach ($stateCase in 'Stopped','Start Pending','Running') { Test-Rollback $pairedCase $stateCase }
}
Write-Host 'upgrade probes passed'
