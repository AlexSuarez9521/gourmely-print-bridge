# The operator must inspect the server immediately before each step.
[CmdletBinding()]param(
    [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$KitHash,
    [Parameter(Mandatory)][ValidateSet('Install','Paper1','Paper2')][string]$Step,
    [switch]$CheckedClosedAndIdle
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if (!$CheckedClosedAndIdle) { throw 'Confirm closed till, no orders or print jobs, empty queues and a witness.' }
. "$PSScriptRoot\kit.ps1"
Assert-TrialKit $KitHash
. "$PSScriptRoot\clock.ps1"
. "$PSScriptRoot\desktop.ps1"
. "$PSScriptRoot\history.ps1"
. "$PSScriptRoot\channel.ps1"
. "$PSScriptRoot\flow.ps1"
Invoke-TrialStep $Step
