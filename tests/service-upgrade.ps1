$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/msi/checks.ps1"
. "$PSScriptRoot/../ops/msi/upgrade.ps1"
function Reject($call) { try { & $call } catch { return }; throw "Accepted at $($MyInvocation.ScriptLineNumber)" }
$good=@'
Fin de la accion 12:00:00: RemoveExistingProducts. Valor devuelto 1.
MSI (s) (50:88) [12:00:01:000]: Executing op: ActionStart(Name=WixFailWhenDeferred,,)
CustomAction WixFailWhenDeferred returned actual error code 1603 (note: fixture)
Fin de la accion 12:00:02: InstallFinalize. Valor devuelto 3.
'@
Assert-LateFailure 1603 $good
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
Write-Host 'upgrade probes passed'
