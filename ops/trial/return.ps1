# Explicit return is immediate. The independent clock can never extend the deadline.
[CmdletBinding()]param(
    [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$KitHash,
    [switch]$Timer
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($Timer -and ![Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) { throw 'Invalid clock account.' }
. "$PSScriptRoot\kit.ps1"
Assert-TrialKit $KitHash -Phase restore
. "$PSScriptRoot\clock.ps1"
. "$PSScriptRoot\desktop.ps1"
. "$PSScriptRoot\history.ps1"
. "$PSScriptRoot\flow.ps1"
Invoke-TrialReturn -Timer:$Timer
