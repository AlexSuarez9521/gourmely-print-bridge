param($Probe)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/trial/kit.ps1"
function Reject($call) { try { & $call } catch { return }; throw "Expected rejection at $($MyInvocation.ScriptLineNumber)" }
if ($Probe -eq 'client') {
    function Get-CimInstance($ClassName,$Filter,$Property,$ErrorAction) {
        if ($ClassName -eq 'Win32_Service') { return [pscustomobject]@{ProcessId=5} }
        [pscustomobject]@{ProcessId=5;ExecutablePath='C:\Windows\System32\msiexec.exe'}
        [pscustomobject]@{ProcessId=7;ExecutablePath=$image}
    }
    function Test-Path($LiteralPath,$ErrorAction) { $pending }
    $pending=$false
    $image='C:\Users\fixture\msiexec.exe'
    Assert-InstallerIdle
    $pending=$true
    Reject { Assert-InstallerIdle }
    $pending=$false
    foreach ($image in @('C:\Windows\System32\msiexec.exe','C:\Windows\SysWOW64\msiexec.exe',$null)) {
        Reject { Assert-InstallerIdle }
    }
} else {
    $dir=Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
    [void][IO.Directory]::CreateDirectory($dir)
    try {
        function Assert-PrivatePath($Path) { }
        $files = @('channel.ps1','clock.ps1','desktop.ps1','flow.ps1','history.ps1','kit.ps1','legacy-image.sha256','legacy.msi','return.ps1','service.msi','stage.ps1','trial.ps1')
        $hashes=foreach ($file in $files) {
            $path=Join-Path $dir $file
            [IO.File]::WriteAllText($path,$file)
            (Get-FileHash -LiteralPath $path).Hash
        }
        $index=Join-Path $dir 'inventory.sha256'
        [IO.File]::WriteAllLines($index,[string[]]$hashes)
        $expected=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes(($hashes -join ''))))
        Assert-TrialInventory $dir $expected install
        foreach ($file in 'service.msi','channel.ps1','trial.ps1','stage.ps1') { [IO.File]::Delete((Join-Path $dir $file)) }
        Assert-TrialInventory $dir $expected restore
        Reject { Assert-TrialInventory $dir $expected install }
        Reject { Assert-TrialInventory $dir $expected remove }
        [IO.File]::WriteAllText((Join-Path $dir 'legacy.msi'),'other')
        Reject { Assert-TrialInventory $dir $expected restore }
        $hashes[7]=(Get-FileHash (Join-Path $dir 'legacy.msi')).Hash
        [IO.File]::WriteAllLines($index,[string[]]$hashes)
        Reject { Assert-TrialInventory $dir $expected restore }
    } finally { [IO.Directory]::Delete($dir,$true) }
}
Write-Host 'Guard probes passed'
