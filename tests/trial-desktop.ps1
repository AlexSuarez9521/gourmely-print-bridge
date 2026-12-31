param($Readback, $Info, $Account)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:trace=@()
function Write-TrialDiagnostic($Stage,$Failure) { $script:trace+=$Stage }
function Check($ok) { if (!$ok) { throw "Failed line $($MyInvocation.ScriptLineNumber)" } }
function Reject($code) {
    try { & $code | Out-Null } catch {
        if ($_.Exception.Message -notlike 'Trial desktop*') { throw 'Unexpected diagnostic' }
        return
    }
    throw "Expected rejection at $($MyInvocation.ScriptLineNumber)"
}

# Never enter a native boundary, even if run on Windows.
$path = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
$sid = 'S-1-5-21-1-2-3-1001'
$digest = 'B' * 64
$boot = [datetime]::UtcNow
$session = [pscustomobject]@{Sid=$sid; Id=2; ShellPid=77; Account='TEST\fixture'}
$worker = [pscustomobject]@{ProcessId=12; SessionId=2; ExecutablePath=$path}
$process = [pscustomobject]@{Id=12; Handle=1; StartTime=$boot; HasExited=$false; Path=$path}
$process | Add-Member ScriptMethod Dispose {}
$process | Add-Member ScriptMethod Kill { $script:stops++; $script:count = 0 }
$process | Add-Member ScriptMethod WaitForExit { $true }
$health = [pscustomobject]@{ok=$true;version='0.1.9';configuration_security=$null
    relay=[pscustomobject]@{paired=$true;connected=$false;ledger_recovered=$null}
    local_print_intents=[pscustomobject]@{ok=$true}}
$count=1; $listener=12; $queues=1; $jobs=0; $stops=0; $starts=0; $task=$null; $registrations=0; $badQueues=$false
$service=$false; $limited=$true; $loggedIn=$true
function Start-Sleep($Milliseconds) { Advance-Clock $Milliseconds }
function Get-Process { $process }
function Get-CimInstance($ClassName,$Filter) {
    if ($ClassName -eq 'Win32_Service') { if ($service) { 'running' }; return }
    for ($i=0; $i -lt $count; $i++) { $worker }
}
function Invoke-CimMethod { [pscustomobject]@{ReturnValue=0;Sid=$sid} }
function Get-NetTCPConnection { if ($count) { [pscustomobject]@{OwningProcess=$listener;LocalPort=8181;LocalAddress='127.0.0.1'} } }
function Get-Printer { if ($queues) { [pscustomobject]@{Name='Fake'} } }
function Get-PrintJob { if ($badQueues) { throw 'PRIVATE' }; if ($jobs) { 'PRIVATE' } }
function Get-ScheduledTask { if ($task) { $task } }
function Register-ScheduledTask($TaskName,$Action,$Settings,$Principal,$Description) {
    $script:registrations++
    $script:task = [pscustomobject]@{TaskName=$TaskName;Actions=@($Action);Principal=$Principal;Description=$Description;Triggers=$null;State='Ready'}
}
function New-ScheduledTaskAction($Execute,$WorkingDirectory) { [pscustomobject]@{Execute=$Execute;WorkingDirectory=$WorkingDirectory;Arguments=$null} }
function New-ScheduledTaskPrincipal($UserId,$LogonType,$RunLevel) { [pscustomobject]@{UserId=$UserId;LogonType=$LogonType;RunLevel=$RunLevel} }
function New-ScheduledTaskSettingsSet { 'settings' }
function Get-ScheduledTaskInfo { [pscustomobject]@{LastRunTime=[datetime]'1999-01-01';LastTaskResult=0x41303} }
$script:request=$false
function Test-TrialMark($name) { $script:request }
function Set-TrialMark($name) { $script:request=$true }
function Start-ScheduledTask { $script:starts++; $script:count=1 }
function Unregister-ScheduledTask { $script:task=$null }
$issues = $null
[void][Management.Automation.Language.Parser]::ParseFile((Resolve-Path ./ops/trial/desktop.ps1).Path,[ref]$null,[ref]$issues)
Check ($issues.Count -eq 0)
. ./ops/trial/desktop.ps1
$script:clock=$null
$script:autoAt=0
function Start-TrialObservation {
    $script:clock=[pscustomobject]@{Elapsed=[timespan]::Zero}
    $script:clock
}
function Advance-Clock($Milliseconds) {
    if ($script:clock) {
        $script:clock.Elapsed=$script:clock.Elapsed.Add([timespan]::FromMilliseconds($Milliseconds))
    }
}
function Get-CashierShell { if ($loggedIn) { $session } }
function Get-LegacyHash { $digest }
function Get-LegacyStatus { $health }
function Assert-LimitedDesktop { if (!$limited) { throw 'PRIVATE' } }

$original = Get-TrialDesktop
Check ($original.ProcessId -eq 12 -and $original.Sid -ceq $sid -and !$original.Connected -and $original.Hash -eq $digest)
$health.version='0.2.0'; Reject { Get-TrialDesktop }; $health.version='0.1.9'
$health.relay.paired=$false; Reject { Get-TrialDesktop }; $health.relay.paired=$true
$health.local_print_intents.ok=$false; Reject { Get-TrialDesktop }; $health.local_print_intents.ok=$true
$worker.ExecutablePath='unexpected'; Reject { Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() } }; $worker.ExecutablePath=$path
$worker.SessionId=0; Reject { Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() } }; $worker.SessionId=2
$badQueues=$true; Reject { Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() } }; $badQueues=$false
$listener=44; Reject { Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() } }; $listener=12
$count=2; Reject { Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() } }; $count=1
$process.StartTime=$boot.AddSeconds(1); Reject { Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() } }; $process.StartTime=$boot
$queues=0; Reject { Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() } }; $queues=1
$jobs=1; Reject { Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() } }; $jobs=0
Reject { Stop-TrialDesktop $original -AcquireStop { throw 'Late clock' } }
$lease=[IO.MemoryStream]::new()
Reject { Stop-TrialDesktop $original -AcquireStop { $script:jobs=1; $lease } }
Check (!$lease.CanWrite -and $stops -eq 0)
$script:jobs=0
Check ($stops -eq 0)
Stop-TrialDesktop $original -AcquireStop { [IO.MemoryStream]::new() }
Check ($stops -eq 1)
$loggedIn=$false
Check ((Restore-TrialDesktop $original) -eq $false)
Check ($registrations -eq 0)
$loggedIn=$true; $service=$true; Reject { Restore-TrialDesktop $original }; $service=$false
$digest='A'*64; Reject { Restore-TrialDesktop $original }; $digest='B'*64
$session.Sid='S-1-5-21-1-2-3-1002'; Reject { Restore-TrialDesktop $original }; $session.Sid=$sid
$limited=$false; Reject { Restore-TrialDesktop $original }; $limited=$true
Check ($starts -eq 0)
$task = [pscustomobject]@{TaskName="GourmelyPrint-Trial019-$($original.Hash.Substring(0,20))-12";Description='foreign'}
Reject { Restore-TrialDesktop $original }
Check ($task.Description -ceq 'foreign' -and $starts -eq 0 -and $registrations -eq 0)
$task=$null
# A desktop already restored by the user's startup entry wins without a task.
$count=1; Check (Restore-TrialDesktop $original)
Check ($starts -eq 0 -and $registrations -eq 0)
$count=0
Check (Restore-TrialDesktop $original)
Check (Restore-TrialDesktop $original)
Check ($starts -eq 1 -and $registrations -eq 1 -and $null -eq $task)
$count=2; Reject { Restore-TrialDesktop $original }
Check ($starts -eq 1)
# The same task can read back with a bare user name. Resolve the actual SID;
# a matching name alone is not evidence of ownership.
$resolved=$sid
$script:task=$null
$script:starts=0
$script:registrations=0
$script:count=0
$script:listener=12
$script:ticks=0
$script:afterRegister=''
$script:taskResult=0x41303
$script:ranAt=[datetime]'1999-11-30'
$script:waitForListener=0
$script:viewer=$false
$script:request=$false
$script:healthyChecks=0
function Resolve-TrialAccountSid($Account) {
    if ($Account -ne 'fixture') { throw 'Unexpected identity lookup' }
    $resolved
}
function Get-ScheduledTaskInfo { [pscustomobject]@{LastRunTime=$script:ranAt;LastTaskResult=$script:taskResult} }
function Get-LegacyStatus { $script:healthyChecks++; $health }
function Start-Sleep($Milliseconds) {
    Advance-Clock $Milliseconds
    if ($script:autoAt -and $script:ticks+1 -eq $script:autoAt) { $script:count++ }
    $script:ticks++
    if ($script:viewer -and $script:ticks -ge 3) { $script:count=0;$script:viewer=$false }
    if ($script:waitForListener -gt 0) { $script:waitForListener-- }
}
function Get-NetTCPConnection {
    if ($count -and !$script:viewer -and !$script:waitForListener) {
        [pscustomobject]@{OwningProcess=$listener;LocalPort=8181;LocalAddress='127.0.0.1'}
    }
}
function Register-ScheduledTask($TaskName,$Action,$Settings,$Principal,$Description) {
    $script:registrations++
    if ($script:clock -and $script:clock.Elapsed.TotalSeconds -lt 8) { throw 'Early fallback' }
    $Principal.UserId='fixture'
    $script:task=[pscustomobject]@{TaskName=$TaskName;Actions=@($Action);Principal=$Principal;Description=$Description;Triggers=$null;State='Ready'}
    if ($afterRegister -eq 'viewer') { $script:count=1; $script:viewer=$true }
    if ($afterRegister -eq 'startup') { $script:count=1; $script:waitForListener=5 }
}
function Start-ScheduledTask {
    if ($script:count) { throw 'Double launch' }
    $script:starts++; $script:count=1; $script:waitForListener=12
}
function Test-TrialMark($name) { if ($name -ne 'desktop-requested') {throw 'Unexpected mark'}; $script:request }
function Set-TrialMark($name) { if ($name -ne 'desktop-requested') {throw 'Unexpected mark'}; $script:request=$true }
# The ordinary logon entry appears 7.5 s after observation begins. It wins
# without even registering a second launcher. No wall-clock sleep in mocks.
$script:autoAt=15
Check (Restore-TrialDesktop $original)
Check ($count -eq 1 -and !$task -and !$request -and $starts -eq 0 -and $registrations -eq 0)
$script:autoAt=0; $count=0; $ticks=0
Check (Restore-TrialDesktop $original)
Check ($starts -eq 1 -and $registrations -eq 1 -and !$task -and $request)
# A different SID must never start, remove or accept that task.
$count=0; $request=$false; $resolved='S-1-5-21-1-2-3-1999'
Reject { Restore-TrialDesktop $original }
Check ($starts -eq 1 -and $task -and !$request -and 'task-principal' -in $trace)
# A healthy, offline desktop can win the race. The clock must accept that
# exact user and remove only the verified, unused task. No second start.
$resolved=$sid; $count=1; $beforeHealth=$healthyChecks
Check (Restore-TrialDesktop $original)
Check (!$task -and $starts -eq 1 -and $healthyChecks -ge $beforeHealth+4)
# A transient, same-name viewer is not readiness. Wait for it to leave.
$viewer=$true; $ticks=0
Check (Restore-TrialDesktop $original)
Check (!$task -and $starts -eq 2 -and !$viewer)
# Startup can also win immediately after registration, before the port binds.
$count=0; $request=$false; $afterRegister='startup'
Check (Restore-TrialDesktop $original)
Check (!$task -and $starts -eq 2 -and !$request)
$count=0; $afterRegister=''; $taskResult=0; $ranAt=[datetime]::UtcNow
Reject { Restore-TrialDesktop $original }
Check ($task -and $starts -eq 2)
$taskResult=0x41303; $ranAt=[datetime]'1999-11-30'; $request=$true
Reject { Restore-TrialDesktop $original }
Check ($task -and $starts -eq 2)
$task=$null; $request=$false; $count=1; $listener=44
Reject { Restore-TrialDesktop $original }
Check ($starts -eq 2 -and $stops -eq 1)
Check ('probe-listener' -in $trace)
$listener=12
# No listener and a persistent viewer must not trigger a second process.
$viewer=$true; $ticks=-2000
Reject { Restore-TrialDesktop $original }
Check (!$task -and $starts -eq 2 -and $stops -eq 1 -and 'wait-listener' -in $trace)
$viewer=$false
# A viewer arriving during preflight and then exiting must not cost a clock tick.
$count=0; $ticks=0; $afterRegister='viewer'; $request=$false
Check (Restore-TrialDesktop $original)
Check ($starts -eq 3 -and !$task -and !$viewer -and $request)
# Observed on Windows 10 Home, 30 Dec 2026: 0.1.9 was asked to start at 22:48:45
# and was not listening 11 s later. A slow start is not a failed return.
$count=0; $ticks=0; $afterRegister=''; $request=$false; $task=$null
$slow={ $script:starts++; $script:count=1; $script:waitForListener=$script:slowTicks }
Set-Item function:Start-ScheduledTask $slow
$slowTicks=200                                  # 100 s without a listener
$before=$starts
Check (Restore-TrialDesktop $original)
Check ($starts -eq $before+1 -and !$task -and $request -and $clock.Elapsed.TotalSeconds -gt 100)
# The user's own logon entry can be as slow. Never start a second copy.
$count=1; $request=$false; $waitForListener=200; $before=$starts
Check (Restore-TrialDesktop $original)
Check ($starts -eq $before -and !$request)
# Bounded: a program that never listens still fails, and says where.
$waitForListener=100000; $trace=@()
Reject { Restore-TrialDesktop $original }
Check ($clock.Elapsed.TotalSeconds -ge 180 -and $clock.Elapsed.TotalSeconds -lt 215 -and 'wait-listener' -in $trace -and $starts -eq $before)
$waitForListener=0
function Busy($action) {
    try { & $action | Out-Null } catch { return }
    throw "Expected busy at $($MyInvocation.ScriptLineNumber)"
}
$script:queue='Unused A'
$script:jobId=4
$script:submitted=[datetime]'2026-04-12T08:31:11Z'
$script:extra=$false
function Get-Printer {
    [pscustomobject]@{Name=$script:queue}
    [pscustomobject]@{Name='Unused B'}
}
function Get-PrintJob($PrinterName) {
    if ($PrinterName -eq 'Unused B') { [pscustomobject]@{Id=7;SubmittedTime=$boot};return }
    [pscustomobject]@{Id=$script:jobId;SubmittedTime=$script:submitted;DocumentName='PRIVATE'}
    if ($script:extra) { [pscustomobject]@{Id=42;SubmittedTime=$boot} }
}
$snapshot=@(Get-TrialQueueBaseline)
Check ($snapshot.Count -eq 2)
$serialized = @{Jobs=$snapshot} | ConvertTo-Json -Depth 4
Check ($serialized -notmatch 'PRIVATE|DocumentName')
$accepted = ($serialized | ConvertFrom-Json).Jobs
Assert-LegacyIdle $accepted
# After reboot the enumeration order and local representation can change.
[Array]::Reverse($accepted)
$script:submitted=$submitted.ToLocalTime()
Assert-LegacyIdle $accepted
Check (@(Get-TrialQueueBaseline).Count -eq 2)
$script:extra=$true; Busy { Assert-LegacyIdle $accepted }; $script:extra=$false
$script:jobId++; Busy { Assert-LegacyIdle $accepted }; $script:jobId--
$script:submitted=$submitted.AddSeconds(1); Busy { Assert-LegacyIdle $accepted }; $script:submitted=$submitted.AddSeconds(-1)
$script:queue='Different'; Busy { Assert-LegacyIdle $accepted }
foreach ($name in 'cocina','CaJa','TIRILLA 58') {
    $script:queue=$name
    Busy { Get-TrialQueueBaseline }
}
$script:queue='Unused A'
$script:submitted=$null
Busy { Get-TrialQueueBaseline }
# Drive the actual return controller, including the terminal marker. In the
# VM, use the real task properties already validated by Get-OwnedLaunch.
# The cashier, viewer, schedule/start, listener, health and storage stay fake.
. "$PSScriptRoot/../ops/trial/flow.ps1"
function Test-MockCashierSid($Value) {
    try {
        Assert-Cashier ([pscustomobject]@{Sid=$Value;ShellPid=$session.ShellPid})
        return $true
    } catch {
        if ($_.Exception.Message -cne 'Session') { throw }
        return $false
    }
}
Check (Test-MockCashierSid $sid)
Check (!(Test-MockCashierSid 'S-1-5-21-1-2-3-500'))
Check (!(Test-MockCashierSid 'S-1-5-21-1-2-3-501'))
if ($Readback) {
    # Get-OwnedLaunch has verified the real task on the host. Replay its
    # identity form, not the runner's privileges, in the synthetic session.
    $observed=$Readback.Principal.UserId
    if (!$observed -or !$Account.Sid -or !$Account.Account) { throw 'Missing scheduler identity' }
    $mapped=if ($observed -eq $Account.Sid) { $sid }
        elseif ($observed -eq $Account.Account) { $session.Account }
        elseif ($observed -eq $Account.Account.Split('\')[-1]) { $session.Account.Split('\')[-1] }
        else { throw 'Unrecognized scheduler identity' }
    $fixturePrincipal=[pscustomobject]@{
        UserId=$mapped;LogonType=$Readback.Principal.LogonType;RunLevel=$Readback.Principal.RunLevel
    }
    Write-Host "Runner SID eligible as cashier (mock token): $(Test-MockCashierSid $Account.Sid)"
    $taskResult=$Info.LastTaskResult
    $ranAt=$Info.LastRunTime
    function Register-ScheduledTask($TaskName,$Action,$Settings,$Principal,$Description) {
        $script:registrations++
        $script:task=[pscustomobject]@{
            TaskName=$TaskName;Description=$Description;Actions=$Readback.Actions
            Principal=$fixturePrincipal;Triggers=$Readback.Triggers;State=$Readback.State
        }
    }
}
$marks=@{returning=$true}
function Read-TrialPlan { [pscustomobject]@{ Desktop=$original;Deadline='1' } }
function Test-TrialMark($Name) { $marks.ContainsKey($Name) }
function Set-TrialMark($Name) { $marks[$Name]=$true }
function Stop-ReturnClock { $marks['disarmed']=$true }
function Open-TrialGate { [IO.MemoryStream]::new() }
function Open-TrialLaunchGate { [IO.MemoryStream]::new() }
function Assert-InstallerIdle {}
function Get-TrialEdition { 'legacy' }
function Assert-PreviousRestored {}
function Assert-TrialHistory([switch]$Restored) { Check $Restored.IsPresent }
function Invoke-TrialMsi { throw 'No installer in the desktop fixture' }
$count=1; $viewer=$true; $ticks=-2000; $afterRegister=''; $trace=@()
$starts=0; $registrations=0; $healthyChecks=0
Reject { Invoke-TrialReturn -Timer }
Check ($marks['machine-restored'] -and !$marks['done'] -and !$marks['disarmed'])
if ($Readback) {
    Write-Host "Viewer blocked: preflight=$('preflight' -in $trace) wait-listener=$('wait-listener' -in $trace) registrations=$registrations starts=$starts"
}
Check ($starts -eq 0 -and $registrations -eq 0 -and 'wait-listener' -in $trace)
# The cashier closes the viewer during observation on the next clock tick.
$ticks=0
Invoke-TrialReturn -Timer 6>$null
Check ($marks['done'] -and $marks['disarmed'] -and $marks['desktop-requested'])
Check ($starts -eq 1 -and !$task -and $registrations -eq 1 -and $healthyChecks -ge 4)
Invoke-TrialReturn -Timer 6>$null
Check ($starts -eq 1 -and 'verified' -in $trace)
if ($Readback) { Write-Host 'Simulated cashier and viewer: one request, verified twice, done' }
Write-Host 'Desktop probes passed'
