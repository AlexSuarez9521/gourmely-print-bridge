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
$root=$task.Actions[0].WorkingDirectory
Check ($task.Actions[0].Execute -ceq 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe')
$expected='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $root + '\return.ps1" -Timer -KitHash ' + $KitHash
Check ($task.Actions[0].Arguments -ceq $expected)
$task.Actions[0].Arguments=$expected.Replace('-ExecutionPolicy Bypass ', '')
Reject { Stop-ReturnClock }
Check ($null -ne $task)
$task.Actions[0].Arguments=$expected
Reject { Start-ReturnClock }
$KitHash='bB'*32
Stop-ReturnClock
Check ($null -eq $task)
Start-ReturnClock
$task.Actions[0].Arguments='different'
Reject { Stop-ReturnClock }
Check ($null -ne $task)
# Parse only the rehearsal orchestration; replace every OS boundary with a fake.
$parseErrors=$null
$tree=[Management.Automation.Language.Parser]::ParseFile(
    "$PSScriptRoot/../ops/msi/lab.ps1", [ref]$null, [ref]$parseErrors)
Check (!$parseErrors)
$shell=$tree.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'Invoke-LabWindowsShell'}, $false)
$invoke='& "$env:SystemRoot/System32/WindowsPowerShell/v1.0/powershell.exe" -NoProfile -NonInteractive @args'
Check ($shell.Extent.Text.Contains($invoke))
. ([scriptblock]::Create($shell.Extent.Text.Replace($invoke, '$LASTEXITCODE=71')))
foreach ($mode in '-File','-Command') {
    $errorText=''
    try { Invoke-LabWindowsShell -ExecutionPolicy RemoteSigned $mode fixture } catch { $errorText=$_.Exception.Message }
    if ($mode -eq '-File') { Check ($errorText -ceq 'Timed trial rehearsal failed (71)') }
    else { Check ($errorText -ceq 'Trial shell failed (71)') }
}
$body=$tree.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'Invoke-RestrictedTrial'}, $false)
. ([scriptblock]::Create($body.Extent.Text))
function Invoke-LabWindowsShell {
    $cmd=$args[1]
    if ($args[0] -eq '-Command') {
        $syntax=$null
        [void][Management.Automation.Language.Parser]::ParseInput($cmd, [ref]$null, [ref]$syntax)
        Check (!$syntax)
    }
    if ($cmd -eq 'Get-ExecutionPolicy -Scope LocalMachine') { return $script:policy }
    if ($cmd -like 'Set-ExecutionPolicy *') {
        $script:policy=($cmd -split ' ')[4]
    } elseif ($cmd -eq 'RemoteSigned') {
        Check ($script:policy -eq 'Restricted')
        $script:ran=$true
        if ($failure -eq 'trial') { throw 'Trial failed' }
    } elseif ($cmd -like '*Get-ExecutionPolicy -Scope Process*') {
        if ($failure -eq 'override' -and $script:policy -eq 'Restricted') { throw 'Policy override' }
    } else { throw 'Unexpected Windows command' }
}
foreach ($failure in 'none','trial','override') {
    $script:policy='Undefined'
    $script:ran=$false
    if ($failure -eq 'none') { Invoke-RestrictedTrial 6>$null }
    else { Reject { Invoke-RestrictedTrial 6>$null } }
    Check ($script:ran -eq ($failure -ne 'override'))
    Check ($script:policy -eq 'Undefined')
}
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
