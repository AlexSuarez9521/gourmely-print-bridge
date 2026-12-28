# Evaluate the compiled LaunchCondition in the installer's own language.
# Options=1 ignores the host state. Never invoke an action or create a service.
param([Parameter(Mandatory)][string]$Path)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../lab-handover.ps1"
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows

. "$PSScriptRoot/guard.ps1"
Add-Type -Path "$PSScriptRoot/LinkedMsi.cs"
Write-Host 'Opening linked MSI with machine state ignored'
$session = [LinkedMsi]::new($Path)
try {
    Assert-LinkedService $session
} finally {
    $session.Dispose()
}
