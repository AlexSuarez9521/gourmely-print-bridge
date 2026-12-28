# Windows PowerShell 5.1 x64. Operator verifies this script independently.
[CmdletBinding()]param([Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$KitHash)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$live='C:\Program Files\GourmelyPrint Trial'
$dst=$live + '.staging-' + [guid]::NewGuid().ToString('N')
if ($PSVersionTable.PSEdition -ne 'Desktop' -or ![Environment]::Is64BitProcess -or
    !([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Elevated Windows PowerShell x64 required.' }
if (Test-Path -LiteralPath $live) { throw 'Trial directory exists. Do not reuse a previous trial.' }
$acl = [Security.AccessControl.DirectorySecurity]::new()
$acl.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
[void][IO.Directory]::CreateDirectory($dst,$acl)
$files = @('channel.ps1','clock.ps1','desktop.ps1','flow.ps1','history.ps1','kit.ps1','legacy-image.sha256','legacy.msi','return.ps1','service.msi','stage.ps1','trial.ps1')
foreach ($file in $files) {
    $src=Get-Item -LiteralPath (Join-Path $PSScriptRoot $file)
    if ($src.PSIsContainer -or ($src.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected kit item.' }
    # Copy bytes, not the source directory's access rules. Never overwrite a file.
    $reader=[IO.File]::OpenRead($src.FullName)
    try {
        $out=[IO.File]::Open((Join-Path $dst $file),[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try { $reader.CopyTo($out); $out.Flush($true) } finally { $out.Dispose() }
    } finally { $reader.Dispose() }
}
# Hash the ordered file digests before loading any copied script. The expected
# digest comes from the operator's independently verified handoff, not the kit.
$hashes=foreach ($file in $files) { (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $dst $file)).Hash }
$sha=[Security.Cryptography.SHA256]::Create()
try {
    $sum=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes(($hashes -join '')))).Replace('-','')
    if ($sum -ne $KitHash) { throw 'Untrusted kit. Nothing installed.' }
} finally { $sha.Dispose() }
[IO.File]::WriteAllLines((Join-Path $dst 'inventory.sha256'),[string[]]$hashes,[Text.Encoding]::ASCII)
# The staged helpers now match the independent digest; pin each new owner
# and read back the entire protected set before publishing the live path.
. "$dst\kit.ps1"
Assert-PrivatePath $dst
foreach ($file in ($files + @('inventory.sha256'))) {
    Protect-TrialFile (Join-Path $dst $file)
}
Assert-TrialInventory $dst $KitHash install
# Same protected parent, no replacement. Failed staging never publishes a helper.
[IO.Directory]::Move($dst,$live)
. "$live\kit.ps1"
Assert-TrialKit $KitHash
Write-Host 'Kit staged. No changes to printing.'
