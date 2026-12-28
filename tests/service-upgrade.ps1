$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../ops/msi/checks.ps1"
. "$PSScriptRoot/../ops/msi/upgrade.ps1"
function Reject($call) { try { & $call } catch { return }; throw "Accepted at $($MyInvocation.ScriptLineNumber)" }
$good=@'
Fin de la accion 12:00:00: RemoveExistingProducts. Valor devuelto 1.
MSI (s) (50:88) [12:00:01:000]: Executing op: ActionStart(Name=WixFailWhenDeferred,,)
CustomAction WixFailWhenDeferred returned actual error code 1603 (note: fixture)
Fin de la accion 12:00:02: InstallFinalize. Valor devuelto 3.
'@
Assert-LateFailure 1603 $good
Reject { Assert-LateFailure 0 $good }
Reject { Assert-LateFailure 1603 ("CustomAction WixFailWhenDeferred returned actual error code 1603`n" +
    $good.Replace('CustomAction WixFailWhenDeferred','CustomAction Transfer')) }
Reject { Assert-LateFailure 1603 'Error 1603. WIXFAILWHENDEFERRED=1' }
Reject { Assert-LateFailure 1603 ($good.Replace('RemoveExistingProducts','AppSearch')) }
Reject { Assert-LateFailure 1603 ($good.Replace('CustomAction WixFailWhenDeferred','CustomAction Transfer')) }
Reject { Assert-LateFailure 1603 ($good.Replace('devuelto 1','devuelto 3')) }
$baseline=[ordered]@{image='exe';settings='json';acl='service';principal='original';fresh='';files='ledger';updateId='dir-id';updateAcl='service';updateFiles='slots'}
Assert-UpgradeSnapshot $baseline $baseline
foreach ($field in $baseline.Keys) {
    $changed=[ordered]@{} + $baseline
    $changed[$field]='changed'
    Reject { Assert-UpgradeSnapshot $baseline $changed }
}
Write-Host 'upgrade probes passed'
