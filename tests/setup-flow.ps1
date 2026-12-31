# A pretend shop. Cut the power before and after every change and check that the
# computer always ends with exactly one program that prints.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../ops/setup/flow.ps1"
function Check($ok, $why = '') { if (!$ok) { throw "Failed line $($MyInvocation.ScriptLineNumber): $why" } }

$fixture = @{}
function New-Shop($kind = 'legacy', $version = '0.1.9', $paired = $true) {
    $script:shop = @{
        kind = $kind; version = $version; hash = "old-$version"; owner = 'cashier'
        desktop = ($kind -eq 'legacy'); service = ($kind -eq 'service'); signedIn = $true
        resume = $false; state = $null; package = $null; oldStart = ($kind -eq 'legacy'); notice = $null
        steps = 0; cutAt = 0; fail = ''; log = @(); healthy = $true; both = $false; saved = $false; busy = $false; dark = $false
    }
    $shop.paired = $paired
}
class PowerCut : Exception { PowerCut() : base('power') {} }
# Every change is a point where the lights can go out: before it or after it.
function Change($name, $action) {
    $shop.steps++
    if ($shop.steps -eq $shop.cutAt) { $shop.desktop = $false; $shop.dark = $true; throw [PowerCut]::new() }
    if ($shop.fail -eq $name) { throw "fault in $name" }
    & $action
    if ($shop.desktop -and $shop.service) { $shop.both = $true }
    $shop.steps++
    if ($shop.steps -eq $shop.cutAt) { $shop.desktop = $false; $shop.dark = $true; throw [PowerCut]::new() }
}
# In the dark nothing else runs, not even a catch block.
function Light { if ($shop.dark) { throw [PowerCut]::new() } }

function Write-SetupLog($Stage, $Failure) { $shop.log += $Stage }
function Get-KitVersion { '0.2.0' }
function Get-Edition { Light; [pscustomobject]@{ Kind = $shop.kind; Version = $shop.version } }
function Get-ProgramHash { $shop.hash }
function Get-Before {
    if ($shop.busy) { throw 'refused before any change' }
    [pscustomobject]@{ Kind = $shop.kind; Version = $shop.version; Hash = $shop.hash; Paired = $shop.paired; Running = $shop.desktop }
}
function New-SetupState($Version, $Before) { [pscustomobject]@{ Version = $Version; Before = $Before; Phase = ''; Later = $false } }
function Save-State($State) { Light; $copy = $State | ConvertTo-Json -Depth 5; Change 'state' { $shop.state = $copy } }
function Read-State { if ($shop.state) { $shop.state | ConvertFrom-Json } }
function Save-Previous($Before) { Change 'previous' { $shop.package = @{ kind = $shop.kind; version = $shop.version; hash = $shop.hash }; $shop.saved = $true } }
function Register-Resume { Change 'task' { $shop.resume = $true } }
function Unregister-Resume { Light; Change 'untask' { $shop.resume = $false } }
function Start-Notice($Before) { $shop.notice = 'instalando' }
function Set-Notice($Text) { $shop.notice = $Text }
function Wait-PrintersQuiet { if ($shop.fail -eq 'quiet') { throw 'still printing' } }
function Wait-InstallerIdle { Light }
function Test-InstallerIdle { $true }
function Stop-OldProgram($Before) { Change 'stop' { $shop.desktop = $false } }
function Invoke-Msi($Operation) {
    Change $Operation {
        switch ($Operation) {
            'install' {
                Check (!$shop.desktop) 'installed over a running desktop'
                Check $shop.saved 'no way back'
                Check $shop.resume 'nobody would finish'
                $shop.kind = 'service'; $shop.version = '0.2.0'; $shop.hash = 'new'; $shop.service = $true; $shop.owner = 'service'
            }
            'remove' { $shop.kind = 'absent'; $shop.version = ''; $shop.hash = ''; $shop.service = $false; $shop.owner = 'cashier' }
            'previous' {
                $shop.kind = $shop.package.kind; $shop.version = $shop.package.version; $shop.hash = $shop.package.hash
                $shop.service = ($shop.kind -eq 'service')
            }
        }
    }
}
function Assert-ServiceHealthy($Version, $Paired) {
    Light
    if (!$shop.service -or $shop.version -ne $Version) { throw 'no service' }
    if ($Version -eq '0.2.0' -and !$shop.healthy) { throw 'unhealthy' }
}
function Assert-StationKept([switch]$Restored) { if ($shop.fail -eq 'station') { throw 'station changed' } }
function Remove-OldStart { Change 'old-start' { $shop.oldStart = $false } }
function Restore-OldStart { Change 'old-start-back' { $shop.oldStart = $true } }
function Restore-OldProgram($Before) { if ($shop.signedIn) { Change 'desktop' { $shop.desktop = $true } } }

# After a cut the computer starts, someone signs in and the task runs until it is done.
function Restart-Shop {
    $shop.dark = $false; $shop.cutAt = 0; $shop.fail = ''
    if ($shop.kind -eq 'legacy' -and $shop.oldStart) { $shop.desktop = $true }
    for ($i = 0; $i -lt 5 -and $shop.resume; $i++) { try { Invoke-Resume | Out-Null } catch { } }
}
function Assert-OneProgram($why) {
    Check (!$shop.both) "$why printed twice"
    Check ($shop.desktop -xor $shop.service) "$why desktop=$($shop.desktop) service=$($shop.service)"
    Check (!$shop.resume) "$why task left behind"
    Check (($shop.kind -eq 'service' -and $shop.owner -eq 'service') -or ($shop.kind -eq 'legacy' -and $shop.owner -eq 'cashier')) "$why owner"
}

foreach ($version in '0.1.7', '0.1.8', '0.1.9') {
    New-Shop 'legacy' $version
    Check ((Invoke-Setup) -eq 'done')
    Assert-OneProgram $version
    Check ($shop.service -and !$shop.oldStart -and $shop.notice -eq 'listo' -and (Read-State).Phase -eq 'done')
    Check ((Invoke-Setup) -eq 'already')
}
New-Shop 'absent' '' $false
Check ((Invoke-Setup) -eq 'done' -and $shop.service)
New-Shop 'absent' '' $false; $shop.healthy = $false
Check ((Invoke-Setup) -eq 'returned' -and $shop.kind -eq 'absent' -and !$shop.resume)

# A refusal before starting leaves no trace at all.
New-Shop; $shop.busy = $true
try { Invoke-Setup; throw 'accepted' } catch { Check ($_.Exception.Message -like 'refused*') }
Check ($shop.desktop -and $shop.steps -eq 0 -and !$shop.resume -and !$shop.notice)

foreach ($fault in 'quiet', 'stop', 'install', 'station') {
    New-Shop; $shop.fail = $fault
    if ($fault -eq 'station') {
        # The way back also checks the station, so the task has to insist.
        try { Invoke-Setup | Out-Null; throw 'accepted' } catch { Check ($_.Exception.Message -eq 'station changed') }
        Check $shop.resume; Restart-Shop
    } else { Check ((Invoke-Setup) -eq 'returned') $fault }
    Assert-OneProgram $fault
    Check ($shop.kind -eq 'legacy' -and $shop.oldStart -and $shop.notice -eq 'regreso') $fault
}
New-Shop; $shop.healthy = $false
Check ((Invoke-Setup) -eq 'returned'); Assert-OneProgram 'unhealthy'
Check ($shop.kind -eq 'legacy' -and $shop.version -eq '0.1.9' -and $shop.oldStart)
# Nobody signed in: the previous version waits for its own logon entry.
New-Shop; $shop.healthy = $false; $shop.signedIn = $false
Check ((Invoke-Setup) -eq 'returned' -and $shop.oldStart -and $shop.kind -eq 'legacy')
# Cleaning up is never a reason to take down a program that prints.
New-Shop; $shop.fail = 'old-start'
Check ((Invoke-Setup) -eq 'done' -and $shop.service -and 'old-start-kept' -in $shop.log)

$cuts = 0
foreach ($healthy in $true, $false) {
    for ($at = 1; $at -lt 60; $at++) {
        New-Shop; $shop.healthy = $healthy; $shop.cutAt = $at
        $finished = $false
        try { Invoke-Setup | Out-Null; $finished = $true } catch { Check ($_.Exception.Message -eq 'power') "$at $($_.Exception.Message)" }
        if ($finished) { break }
        $cuts++
        Restart-Shop
        Assert-OneProgram "power cut $at healthy=$healthy"
        if (!$healthy) { Check ($shop.kind -eq 'legacy') "kept an unhealthy program after cut $at" }
    }
    Check $finished 'never reached the end'
}
Check ($cuts -ge 30) $cuts

# Weeks later a person can still ask for the previous version.
New-Shop; Invoke-Setup | Out-Null
Check ((Invoke-GoBack) -eq 'returned'); Assert-OneProgram 'go back'
Check ($shop.kind -eq 'legacy' -and $shop.oldStart)
try { Invoke-GoBack; throw 'twice' } catch { Check ($_.Exception.Message -like 'There is no previous*') }
# From an earlier service, back to that service.
New-Shop 'service' '0.1.99'; $shop.healthy = $false
Check ((Invoke-Setup) -eq 'returned' -and $shop.service -and $shop.version -eq '0.1.99')
Write-Host "Setup flow passed; $cuts power cuts"
