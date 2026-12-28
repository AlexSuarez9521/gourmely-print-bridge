$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/trial/flow.ps1"
function Write-TrialDiagnostic($Stage,$Failure) { }
function Check($condition) { if (!$condition) { throw "Failed: line $($MyInvocation.ScriptLineNumber)" } }
function Reject($action) { try { & $action } catch { return }; throw "Did not reject at line $($MyInvocation.ScriptLineNumber)" }
function Event($name) { $script:events += $name }
function Reset {
    $script:events=@()
    $script:flags=@{}
    $script:edition='legacy'
    $script:fail=''
    $script:online=$true
    $script:loggedIn=$true
    $script:boot=100
    $script:now=110
    $script:plan=$null
}
function Get-TrialDesktop { Event 'capture'; [pscustomobject]@{Sid='cashier';Connected=$online;Hash='image'} }
function Get-TrialQueueBaseline { [pscustomobject]@{Queue='Other';Id=7;Submitted='101'} }
function Assert-LegacyIdle($Expected) {
    Event 'idle'
    if ($fail -eq 'busy' -or $fail -eq 'stuck') {throw 'busy'}
    if (!$Expected -or $Expected[0].Id -ne 7) { throw 'Missing queue baseline' }
}
# The queue reader is a disposable child, never the spooler or the desktop.
$reader=[pscustomobject]@{ExitCode=0; Hung=$false; Killed=$false; Disposed=$false}
$reader | Add-Member ScriptMethod WaitForExit { param($ms) if ($ms -ne 8000) { throw 'No bound' }; !$this.Hung }
$reader | Add-Member ScriptMethod Kill { $this.Killed=$true }
$reader | Add-Member ScriptMethod Dispose { $this.Disposed=$true }
function Start-TrialQueueReader { $script:reader }
Check ((Wait-TrialPaper) -and $reader.Disposed -and !$reader.Killed)
$reader.ExitCode=2
Check (!(Wait-TrialPaper) -and !$reader.Killed)
$reader.Hung=$true
$reader.Disposed=$false
Check (!(Wait-TrialPaper) -and $reader.Disposed -and $reader.Killed)
function Wait-TrialPaper {
    Event 'drain'
    if ($fail -eq 'spooler') { throw 'Unavailable' }
    return ($fail -ne 'stuck')
}
function Save-TrialHistory { Event 'backup'; if ($fail -eq 'backup') {throw 'backup'} }
function Assert-TrialHistory([switch]$Restored,[switch]$Unchanged) {
    Event "history:$Restored"
    if ($Unchanged -and $fail -eq 'drift') { throw 'changed' }
}
function Get-TrialTicks { $now }
function Get-TrialBootWitness { [pscustomobject]@{BootUtc=[datetime]::new($boot);NoInteractiveUser=!$loggedIn} }
function Save-TrialPlan($value) { Set-TrialMark 'plan.json'; $script:plan=$value }
function Read-TrialPlan { if (!$plan) {throw 'No plan'}; $plan }
function Set-TrialMark($name) { $flags[$name]=$true; Event $name }
function Test-TrialMark($name) { $flags.ContainsKey($name) }
function Start-ReturnClock { Event 'start'; if ($fail -eq 'timer') {throw 'timer'}; Set-TrialMark 'armed' }
function Stop-ReturnClock { Event 'disarm' }
function Open-TrialGate {
    if ($script:held -and $script:held.CanWrite) { throw 'Gate still held' }
    $script:held=[IO.MemoryStream]::new()
    $script:held
}
$script:held=$null
function Open-TrialLaunchGate {
    if ($script:launch -and $script:launch.CanWrite) { throw 'Launcher frozen' }
    $script:launch=[IO.MemoryStream]::new()
    $script:launch
}
$script:launch=$null
function Stop-TrialDesktop($Desktop,$AcquireStop,$Baseline) {
    Check ($Baseline.Count -eq 1 -and $Baseline[0].Id -eq 7)
    $lock=& $AcquireStop
    try { Event 'stop'; if ($fail -eq 'stop') {throw 'stop'} } finally { $lock.Dispose() }
}
function Get-TrialEdition { $edition }
function Assert-PreviousCashier($who) { if ($who -ne 'cashier' -or $fail -eq 'sid') {throw 'sid'} }
function Assert-PreviousRestored { Event 'acl' }
function Invoke-TrialMsi($operation) {
    Event $operation
    if ($fail -eq $operation) {throw 'transaction'}
    $script:edition=@{install='service';remove='absent';restore='legacy'}[$operation]
    if ($fail -eq 'suspend' -and $operation -eq 'install') {
        # Simulate a frozen operator after MSI settled, before returning control.
        $script:now=$plan.Deadline
        Invoke-TrialReturn -Timer
        Event 'recovered-without-operator'
    }
}
function Get-LegacyHash { 'image' }
function Restore-TrialDesktop($Desktop) { Event 'resume'; $loggedIn }
function Wait-TrialService {
    Event 'health'
    if (!$online -or $fail -eq 'health') {throw 'unhealthy'}
}
function Test-TrialQueues { Event 'open'; return ($fail -ne 'queues') }
function Send-TrialPaper($Number,$TrialId) {
    Event "paper$Number"
    if ($fail -eq 'ack') { throw 'no ack' }
    if ($fail -eq 'stall') {
        $script:now=$plan.Deadline
        Invoke-TrialReturn -Timer
        Event 'returned-during-send'
    }
    $true
}
function Assert-InstallerIdle { if ($pending) { throw 'installer running' } }
function Assert-ReturnImage($hash) { if ($hash -ne $fromPackage) { throw 'incompatible' } }
$pending=$false
$fromPackage='image'
foreach ($fault in 'backup','busy','timer','drift','stop','install','health','queues','sid') {
    Reset
    $script:fail=$fault
    Reject { Invoke-TrialStep Install }
    Check ($edition -eq 'legacy')
    if ($fault -in 'backup','busy','timer','drift') { Check ('stop' -notin $events) }
    Check ('paper1' -notin $events)
}
Reset
Invoke-TrialStep Install
Check ($edition -eq 'service' -and $events.IndexOf('armed') -lt $events.IndexOf('stop') -and 'armed' -in $events)
Check ('paper1' -notin $events)
Invoke-TrialStep Paper1
Check ('paper1' -in $events)
Reject { Invoke-TrialStep Paper1 }
Check (@($events | Where-Object {$_ -eq 'paper1'}).Count -eq 1)
Check ($edition -eq 'legacy')
Reset
Invoke-TrialStep Install
$script:fail='ack'
Reject { Invoke-TrialStep Paper1 }
Check ($edition -eq 'legacy' -and (Test-TrialMark 'paper1-start'))
Reset
Invoke-TrialStep Install
$script:fail='stall'
Reject { Invoke-TrialStep Paper1 }
Check ('returned-during-send' -in $events -and (Test-TrialMark 'done') -and (Test-TrialMark 'paper1-start'))
Check ($edition -eq 'legacy' -and !(Test-TrialMark 'paper1-ok'))
foreach ($case in 'same-boot','logged-in','ok') {
    Reset
    Invoke-TrialStep Install
    Invoke-TrialStep Paper1
    $script:boot=if ($case -eq 'same-boot') {100} else {120}
    $script:loggedIn=($case -eq 'logged-in')
    if ($case -eq 'ok') {
        Invoke-TrialStep Paper2
        Check ('paper2' -in $events -and (Test-TrialMark 'paper2-ok'))
        $script:loggedIn=$true
        Invoke-TrialReturn
        Check ($edition -eq 'legacy' -and (Test-TrialMark 'done'))
    } else {
        Reject { Invoke-TrialStep Paper2 }
        Check ($edition -eq 'legacy' -and 'paper2' -notin $events)
    }
}
Reset
Invoke-TrialStep Install
$script:online=$false
$script:loggedIn=$false
Invoke-TrialReturn -Timer
Check ($edition -eq 'service')
$script:now=$plan.Deadline
Invoke-TrialReturn -Timer
Check ($edition -eq 'legacy' -and 'disarm' -notin $events -and (Test-TrialMark 'machine-restored'))
$script:loggedIn=$true
Invoke-TrialReturn -Timer
Check ((Test-TrialMark 'done') -and 'disarm' -in $events)
Invoke-TrialReturn
Check (@($events | Where-Object {$_ -eq 'restore'}).Count -eq 1)
foreach ($failure in 'stuck','spooler') {
    Reset
    Invoke-TrialStep Install
    Check ($plan.Jobs.Count -eq 1 -and $plan.Jobs[0].Id -eq 7)
    Invoke-TrialStep Paper1
    $script:fail=$failure
    $script:now=$plan.Deadline
    Invoke-TrialReturn -Timer
    Check ($edition -eq 'legacy' -and (Test-TrialMark 'done') -and (Test-TrialMark 'paper1-unconfirmed'))
    Check ($events.IndexOf('drain') -lt $events.IndexOf('remove') -and 'drain' -in $events)
}
Reset
Invoke-TrialStep Install
$script:fail='busy'
Invoke-TrialReturn
Check ($edition -eq 'legacy' -and 'drain' -notin $events)
Reset
Invoke-TrialStep Install
$script:fail='restore'
Reject { Invoke-TrialReturn }
Check ($edition -eq 'absent' -and 'disarm' -notin $events)
$script:fail=''
Invoke-TrialReturn -Timer
Check ($edition -eq 'legacy' -and (Test-TrialMark 'done'))
Reset
$script:fail='suspend'
Reject { Invoke-TrialStep Install }
Check ('recovered-without-operator' -in $events -and $edition -eq 'legacy' -and (Test-TrialMark 'done'))
Check (!(Test-TrialMark 'installed') -and @($events | Where-Object { $_ -eq 'restore' }).Count -eq 1)
Reset
$fromPackage='different'
$pending=$false
Reject { Invoke-TrialStep Install }
Check ($edition -eq 'legacy' -and 'stop' -notin $events -and 'install' -notin $events)
Reset
$fromPackage='image'
function Invoke-TrialMsi($operation) {
    if ($operation -eq 'install') { $script:pending=$true; throw 'MSI wait timeout' }
    $script:edition=@{remove='absent';restore='legacy'}[$operation]
}
Reject { Invoke-TrialStep Install }
Check ($pending -and !(Test-TrialMark 'done') -and 'disarm' -notin $events -and 'resume' -notin $events)
Reject { Invoke-TrialReturn -Timer }
$script:pending=$false
$script:edition='service'
Invoke-TrialReturn -Timer
Check ($edition -eq 'legacy' -and (Test-TrialMark 'done') -and 'disarm' -in $events)
Write-Output 'Trial flow probes passed'
