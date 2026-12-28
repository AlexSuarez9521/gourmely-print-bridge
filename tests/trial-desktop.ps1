Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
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
function Start-Sleep { }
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
function Get-ScheduledTaskInfo { [pscustomobject]@{LastRunTime=[datetime]'1999-01-01'} }
function Start-ScheduledTask { $script:starts++; $script:count=1 }
function Unregister-ScheduledTask { $script:task=$null }
$issues = $null
[void][Management.Automation.Language.Parser]::ParseFile((Resolve-Path ./ops/trial/desktop.ps1).Path,[ref]$null,[ref]$issues)
Check ($issues.Count -eq 0)
. ./ops/trial/desktop.ps1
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
Write-Host 'Desktop probes passed'
