# Exercise real registration logic only against local in-memory functions.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/trial/clock.ps1"
$KitHash='B'*64
$record=[pscustomobject]@{Id=[guid]::NewGuid().ToString('D')}
$task=$null
$unsafe=$false
$active=$false
$failStart=$false
function Check($ok) { if (!$ok) { throw "Assertion at $($MyInvocation.ScriptLineNumber)" } }
function Reject($step) { try { & $step } catch { return }; throw 'Expected refusal' }
function Read-TrialPlan { return $record }
function Get-ScheduledTask { if ($task) { $task } }
function New-ScheduledTaskAction($Execute,$Argument,$WorkingDirectory) {
    [pscustomobject]@{ Execute=$Execute; Arguments=$Argument; WorkingDirectory=$WorkingDirectory }
}
function New-ScheduledTaskPrincipal($UserId,$LogonType,$RunLevel) {
    Check ($LogonType -eq 'ServiceAccount' -and $RunLevel -eq 'Highest')
    [pscustomobject]@{UserId=$UserId}
}
function New-ScheduledTaskSettingsSet { [pscustomobject]@{ Enabled=$true; RunOnlyIfNetworkAvailable=$unsafe } }
function New-ScheduledTaskTrigger([switch]$Once,[switch]$AtStartup,$At,$RepetitionInterval) {
    $kind=if ($AtStartup) { 'MSFT_TaskBootTrigger' } else {
        Check ($Once -and $RepetitionInterval.TotalSeconds -eq 60)
        'MSFT_TaskTimeTrigger'
    }
    [pscustomobject]@{Enabled=$true;CimClass=@{CimClassName=$kind};Repetition=@{Interval='PT1M'}}
}
function Register-ScheduledTask($TaskName,$Description,$Principal,$Action,$Trigger,$Settings) {
    $script:task=[pscustomobject]@{TaskName=$TaskName;Description=$Description;Principal=$Principal;Settings=$Settings
        Actions=@($Action);Triggers=$Trigger}
}
function Start-ScheduledTask { if (!$failStart) { $script:active=$true } }
function Test-TrialMark($name) { $name -eq 'armed' -and $active }
function Start-Sleep { }
function Unregister-ScheduledTask { $script:task=$null }
$unsafe=$true
Reject { Start-ReturnClock }
Check (!$active)
Stop-ReturnClock
$unsafe=$false
$failStart=$true
Reject { Start-ReturnClock }
Stop-ReturnClock
$failStart=$false
Start-ReturnClock
Check ($active -and $task.Principal.UserId -eq 'S-1-5-18')
Check ($task.Actions[0].Arguments.EndsWith("return.ps1`" -Timer -KitHash $KitHash"))
Reject { Start-ReturnClock }
$KitHash='bB'*32
Stop-ReturnClock
Check ($null -eq $task)
Start-ReturnClock
$task.Actions[0].Arguments='different'
Reject { Stop-ReturnClock }
Check ($null -ne $task)
'Trial clock probes passed'
. "$PSScriptRoot/../ops/trial/kit.ps1"
$serviceId=38
$other=$false
$busy=$false
function Get-CimInstance($ClassName) {
    if ($ClassName -eq 'Win32_Service') { [pscustomobject]@{ProcessId=$serviceId} }
    else {
        [pscustomobject]@{ProcessId=$serviceId}
        if ($other) { [pscustomobject]@{ProcessId=92} }
    }
}
function Test-Path { $busy }
Assert-InstallerIdle
$other=$true
Reject { Assert-InstallerIdle }
$other=$false
$busy=$true
Reject { Assert-InstallerIdle }
