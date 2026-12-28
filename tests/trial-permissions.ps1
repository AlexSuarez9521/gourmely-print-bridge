$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/trial/kit.ps1"
# No filesystem or Windows ACL writes: emulate an elevated user-created file.
$owner='S-1-5-21-1-2-3-1001'
$ignore=$false
function New-TrialFileAcl { 'private' }
function Get-Item { [pscustomobject]@{Attributes=[IO.FileAttributes]::Normal;PSIsContainer=$false} }
function Get-Acl {
    $a=[pscustomobject]@{}
    $a | Add-Member ScriptMethod GetOwner { [pscustomobject]@{Value=$script:owner} }
    $a | Add-Member ScriptMethod GetAccessRules {
        foreach ($id in @('S-1-5-18','S-1-5-32-544')) {
            [pscustomobject]@{IdentityReference=@{Value=$id};AccessControlType='Allow';FileSystemRights='FullControl'}
        }
    }
    $a
}
function Set-Acl($LiteralPath,$AclObject,$ErrorAction) {
    if ($LiteralPath -ne 'fixture' -or $AclObject -ne 'private') { throw 'Unexpected ACL target' }
    if (!$ignore) { $script:owner='S-1-5-32-544' }
}
Protect-TrialFile 'fixture'
if ($owner -ne 'S-1-5-32-544') { throw 'Owner did not change' }
$owner='S-1-5-21-1-2-3-1001'
$ignore=$true
try { Protect-TrialFile 'fixture' } catch {
    if ($_.Exception.Message -ne 'Unexpected kit owner.') { throw }
    Write-Host 'Verified owner readback'
    return
}
throw 'Did not verify the owner'
