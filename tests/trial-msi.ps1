# Portable: no installer runs. Only the interpretation of its exit code.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/trial/kit.ps1"
$KitHash='A'*64
$script:code=0
function Assert-TrialKit { }
function Start-Process {
    $p=[pscustomobject]@{ExitCode=$script:code}
    $p | Add-Member ScriptMethod WaitForExit { param($ms) $true }
    $p | Add-Member ScriptMethod Dispose { }
    $p
}
function Outcome($operation,$code) {
    $script:code=$code
    try { Invoke-TrialMsi $operation; 'accepted' } catch { 'rejected' }
}
$cases=@(
    @('install',0,'accepted'),@('remove',0,'accepted'),@('restore',0,'accepted'),
    # An open status window defers deleting the old image. The product is gone.
    @('remove',3010,'accepted'),
    @('install',3010,'rejected'),@('restore',3010,'rejected'),
    @('remove',1603,'rejected'),@('remove',1641,'rejected')
)
foreach ($case in $cases) {
    $seen=Outcome $case[0] $case[1]
    if ($seen -ne $case[2]) { throw "$($case[0]) $($case[1]): $seen, expected $($case[2])" }
}
Write-Host 'Trial MSI outcomes passed'
