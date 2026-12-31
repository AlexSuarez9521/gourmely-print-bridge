$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Check($ok) { if (!$ok) { throw "Failed at line $($MyInvocation.ScriptLineNumber)" } }
function Reject($action) {
    try { & $action } catch { return }
    throw "Expected refusal at line $($MyInvocation.ScriptLineNumber)"
}

[xml]$xml = Get-Content ops/msi/service.wxs -Raw
$product = $xml.Wix.Product
# AppSearch must set the very same public property read by LaunchConditions.
$searches = @($product.SelectNodes("*[local-name()='Property'][*[local-name()='RegistrySearch']]"))
Check ($searches.Count -eq 3)
foreach ($prop in $searches) {
    Check ($prop.Id -cmatch '^[A-Z_][A-Z_0-9]*$')
    Check ($prop.Secure -ceq 'yes')
}
$guard = $searches | Where-Object Id -ceq 'EXISTINGSERVICE'
Check ($guard.Id -ceq 'EXISTINGSERVICE' -and $guard.RegistrySearch.Win64 -ceq 'yes' -and
    $guard.RegistrySearch.Root -ceq 'HKLM' -and $guard.RegistrySearch.Name -ceq 'ImagePath' -and
    $guard.RegistrySearch.Key -ceq 'SYSTEM\CurrentControlSet\Services\GourmelyPrint')
$owner = $searches | Where-Object Id -ceq 'SERVICEPRODUCT'
$account = $searches | Where-Object Id -ceq 'SERVICEACCOUNT'
Check ($account.RegistrySearch.Name -ceq 'ObjectName' -and $account.RegistrySearch.Key -ceq $guard.RegistrySearch.Key)
Check ($owner.RegistrySearch.Name -ceq 'ServiceProduct' -and $owner.RegistrySearch.Key -ceq 'SOFTWARE\GourmelyPrint\Installer')
# Never treat an incoming public property as evidence from AppSearch.
$clear = $product.SetProperty | Where-Object Id -ceq SERVICEPRODUCT
Check ($clear.Sequence -ceq 'first' -and $clear.Before -ceq 'AppSearch' -and $clear.Value -ceq '[EmptyServiceClaim]')
Check (!$product.SelectNodes("//*[@Id='EmptyServiceClaim']").Count)
foreach ($condition in $product.Condition) {
    Check ($condition.InnerText.Trim().Length -le 255)
}
$expected='Installed OR NOT EXISTINGSERVICE OR ' +
    '(SERVICEPRODUCT AND WIX_UPGRADE_DETECTED AND SERVICEPRODUCT = WIX_UPGRADE_DETECTED AND ' +
    'SERVICEACCOUNT ~= "NT SERVICE\GourmelyPrint" AND ' +
    '(EXISTINGSERVICE ~= ExpectedImage OR EXISTINGSERVICE ~= ExpandableImage))'
$collision = @($product.Condition | Where-Object { ($_.InnerText.Trim() -replace '\s+',' ') -ceq $expected })
Check ($collision.Count -eq 1 -and $collision[0].Message -ceq 'Ya existe el servicio GourmelyPrint.')
Check (@($product.Condition | Where-Object InnerText -ceq 'Installed OR EXISTINGSERVICE OR (NOT SERVICEACCOUNT AND NOT SERVICEPRODUCT)').Count -eq 1)
foreach ($set in $product.SetProperty | Where-Object Id -cne SERVICEPRODUCT) {
    Check ($set.Before -ceq 'LaunchConditions' -and $set.Sequence -ceq 'both')
}
Check (($product.SetProperty | Where-Object Id -ceq 'ExpectedImage').Value -ceq '"[ProgramFiles64Folder]GourmelyPrint Bridge\print-bridge.exe" --service')
Check (($product.SetProperty | Where-Object Id -ceq 'ExpandableImage').Value -ceq '#%"[ProgramFiles64Folder]GourmelyPrint Bridge\print-bridge.exe" --service')
foreach ($reference in [regex]::Matches($xml.OuterXml, '(?i)\bEXISTINGSERVICE\b')) {
    Check ($reference.Value -ceq $guard.Id)
}
Check ($product.UpgradeCode -eq '12baec8a-ee4c-5a9a-ab76-9574525c0beb' -and
    $product.MajorUpgrade.Schedule -eq 'afterInstallInitialize' -and $product.Language -eq '3082')
$folder = $product.Directory.Directory | Where-Object Id -ceq ProgramFiles64Folder
Check ($folder.Id -ceq 'ProgramFiles64Folder' -and $folder.Directory.Name -ceq 'GourmelyPrint Bridge')
$component = $folder.Directory.Component
Check ($component.File.Name -ceq 'print-bridge.exe' -and $component.File.KeyPath -eq 'yes')
Check ($component.RegistryValue.Name -ceq $owner.RegistrySearch.Name -and $component.RegistryValue.Value -ceq '[ProductCode]' -and
    $component.RegistryValue.Key -ceq $owner.RegistrySearch.Key -and $component.RegistryValue.Root -ceq 'HKLM')
$service = $component.ServiceInstall
Check ($service.Type -eq 'ownProcess' -and $service.Start -eq 'auto' -and
    $service.Account -ceq 'NT SERVICE\GourmelyPrint' -and $service.Arguments -ceq '--service' -and
    !$service.SelectNodes('*[local-name()="ServiceDependency"]').Count -and ($service.ChildNodes | Where-Object Name -ceq 'util:ServiceConfig').FirstFailureActionType -eq 'restart')
Check ($component.ServiceControl.Remove -eq 'uninstall' -and $component.ServiceControl.Wait -eq 'yes')
Check ($product.CloseApplication.CloseMessage -eq 'no' -and !$product.CloseApplication.HasAttribute('TerminateProcess'))
$sequence = $product.InstallExecuteSequence.Custom
function Action($name) { $sequence | Where-Object Action -eq $name }
Check ((Action 'WixCloseApplications').Before -ceq 'BlockBusy' -and (Action 'BlockBusy').Before -ceq 'InstallValidate')
Check ((Action 'BlockBusy').InnerText -ceq 'NOT Installed AND NOT SERVICEPRODUCT AND LegacyBusy')
$guard = @($product.Condition | Where-Object InnerText -ceq 'VersionNT64 AND NOT RollbackDisabled AND NOT DISABLEROLLBACK')
Check ($guard.Count -eq 1 -and $guard[0].Message -like 'Se requiere Windows de 64 bits con reversi?n habilitada.')
Check ((Action 'CheckServiceIdle').Before -ceq 'InstallValidate')
Check ((Action 'CheckServiceIdle').InnerText -ceq 'NOT Installed AND SERVICEPRODUCT AND WIX_UPGRADE_DETECTED')
Check ($product.Binary.SourceFile -ceq '$(var.Exe)')
$idle = $product.CustomAction | Where-Object Id -ceq 'CheckServiceIdle'
Check ($idle.BinaryKey -ceq $product.Binary.Id -and $idle.Execute -ceq 'immediate' -and
    $idle.ExeCommand -ceq '--check-service-upgrade' -and $idle.Return -ceq 'check')
Check ($component.ServiceControl.Start -ceq 'install' -and $component.ServiceControl.Stop -ceq 'both')
$restart = $product.CustomAction | Where-Object Id -ceq 'RestartPreviousService'
Check ($restart.Execute -ceq 'rollback' -and $restart.Impersonate -ceq 'no' -and $restart.Return -ceq 'check')
Check ($restart.BinaryKey -ceq $product.Binary.Id -and $restart.ExeCommand -ceq '--resume-previous-service')
$restartWhen = Action 'RestartPreviousService'
Check ($restartWhen.Before -ceq 'StopServices')
Check ($restartWhen.InnerText -ceq ('Installed AND UPGRADINGPRODUCTCODE AND REMOVE~="ALL" AND SERVICEPRODUCT=ProductCode AND ' +
    'SERVICEACCOUNT ~= "NT SERVICE\GourmelyPrint" AND (EXISTINGSERVICE ~= ExpectedImage OR EXISTINGSERVICE ~= ExpandableImage)'))
foreach ($id in 'Restore','UndoRestore') {
    Check ((Action $id).InnerText -ceq 'Installed AND $Bridge=2 AND NOT UPGRADINGPRODUCTCODE')
}
foreach ($id in 'Transfer','Provision','UndoTransfer') {
    Check ((Action $id).InnerText.StartsWith('NOT Installed AND $Bridge=3 AND NOT SERVICEPRODUCT'))
}
Check ((Action 'Provision').InnerText -match 'AND NOT WIX_UPGRADE_DETECTED$')
Check ((Action 'Transfer').InnerText -match 'AND WIX_UPGRADE_DETECTED$')
foreach ($spec in @(
    'Provision Transfer deferred service-provision',
    'UndoTransfer InstallServices rollback service-restore', 'Transfer UndoTransfer deferred service-transfer',
    'UndoRestore StopServices rollback service-transfer', 'Restore UndoRestore deferred service-restore'
)) {
    $id, $after, $mode, $verb = $spec.Split(' ')
    $ca = $product.CustomAction | Where-Object Id -eq $id
    Check ($ca.FileKey -eq $component.File.Id -and $ca.Impersonate -eq 'no' -and
        $ca.Execute -eq $mode -and $ca.ExeCommand -ceq $verb -and $ca.Return -eq 'check')
    Check ((Action $id).After -ceq $after)
}
foreach ($file in Get-ChildItem ops/msi/*.ps1) {
    $issues = $null
    [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$issues)
    Check ($issues.Count -eq 0)
}
. ./ops/msi/checks.ps1
Assert-Transaction 0 $false ''
Assert-Transaction 1603 $true 'Action ended 19:33:01: BlockBusy. Return value 3.'
Reject { Assert-Transaction 0 $true '' }
Reject { Assert-Transaction 1603 $true 'unrelated' }
Reject { Assert-Transaction 3010 $false '' }
Reject { Assert-Transaction 1603 $false '' }
# Never call the live lab here, even on hosted CI.
. ./ops/lab-handover.ps1
Reject { Assert-LabRunner @{} $true }
Write-Host 'MSI probes passed'

# Use only synthetic files and mock the metadata reader, not the lookup.
function Get-LabFileVersion($Path) { return '3.14.8722.0' }
$fixture = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$one = Join-Path $fixture 'cache-a'
$two = Join-Path $fixture 'cache-b'
try {
    [void][IO.Directory]::CreateDirectory($one)
    Reject { Resolve-LabWix $fixture }
    [IO.File]::WriteAllText((Join-Path $one 'candle.exe'), '')
    Reject { Resolve-LabWix $fixture }
    foreach ($item in @('light.exe', 'WixUtilExtension.dll')) {
        [IO.File]::WriteAllText((Join-Path $one $item), '')
    }
    Check ((Resolve-LabWix $fixture) -ceq $one)
    function Get-LabFileVersion($Path) { return '3.14.1.8722' }
    Reject { Resolve-LabWix $fixture }
    function Get-LabFileVersion($Path) { return '3.11.0.0' }
    Reject { Resolve-LabWix $fixture }
    function Get-LabFileVersion($Path) { return '3.14.8722.0' }
    Copy-Item $one $two -Recurse
    Reject { Resolve-LabWix $fixture }
} finally {
    if (Test-Path $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}

# First failed action, not a message mentioning BlockBusy or a parent failure.
$es = "Fin de la acción 19:33:00: WixCloseApplications. Valor devuelto 1.`r`nFin de la acción 19:33:01: BlockBusy. Valor devuelto 3.`r`nFin de la acción 19:33:01: INSTALL. Valor devuelto 3.`r`n"
Assert-Transaction 1603 $true $es
foreach ($wrong in @('BlockBusyX', 'WixCloseApplications', 'InstallValidate')) {
    Reject { Assert-Transaction 1603 $true ($es.Replace('BlockBusy', $wrong) + $es) }
}
Reject { Assert-Transaction 1603 $true ($es.Replace('3.', '1.')) }
Reject { Assert-Transaction 1603 $true 'PROPERTY CHANGE: BlockBusy. Return value 3.' }
Reject { Assert-Transaction 1603 $true "Property(S): Token = Action ended 11:22:33: BlockBusy. Return value 3." }
Reject { Assert-Transaction 1603 $true '' }
Reject { Assert-Transaction 3010 $true $es }
$logFile = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
try {
    foreach ($encoding in @([Text.Encoding]::UTF8, [Text.Encoding]::Unicode, [Text.Encoding]::BigEndianUnicode,
        [Text.UnicodeEncoding]::new($false, $false), [Text.Encoding]::GetEncoding(1252))) {
        [IO.File]::WriteAllText($logFile, $es, $encoding)
        $decoded = Read-LabLog $logFile
        Check ($decoded -ceq $es)
        Assert-Transaction 1603 $true $decoded
    }
    $lock = [IO.File]::Open($logFile, 'Open', 'ReadWrite', 'None')
    try { Reject { Read-LabLog $logFile 2 } } finally { $lock.Dispose() }
    [IO.File]::WriteAllText($logFile, '')
    Reject { Read-LabLog $logFile 2 }
} finally { [IO.File]::Delete($logFile) }
$sample = @"
MSI (s) (CC:20) [19:33:01:030]: Note: 1: 2205 2: private_key
Property(S): WIX_UPGRADE_DETECTED = private_key
Property(S): LegacyBusy = 1
Property(S): EXISTINGSERVICE = private_key
Error 1722. private_key
$es
"@
$summary = Get-LabDiagnostics $sample
Check ($summary -match 'BlockBusy' -and $summary -match 'INSTALL' -and $summary -match '1722' -and $summary -match '2205')
Check ($summary -match 'LegacyBusy=1' -and $summary -match 'WIX_UPGRADE_DETECTED=set' -and $summary -match 'EXISTINGSERVICE=set')
Check ($summary -notmatch 'private_key')
Check ((Get-LabDiagnostics 'Error 1603.') -match 'LegacyBusy=absent')

Reject { Assert-Transaction 1603 $true 'Action start 20:02:21: BlockBusy. Error 3.' }
Reject { Assert-Transaction 1603 $true 'Action ended 20:02:21: BlockBusy. Error 3.' }
Reject { Assert-Transaction 1603 $true 'Action start 20:02:21: BlockBusy. Return value 3.' }
Reject { Assert-Transaction 1603 $true ($es.Replace('WixCloseApplications', 'SomeAction')) }
Reject { Assert-Transaction 1603 $true ($es.Replace('Valor devuelto 3.', 'Error 3.')) }

# Compile the real interop declarations here without loading Windows Installer.
# Run the same policy with controlled results; only Windows can prove MSI semantics.
Add-Type -Path ./ops/msi/LinkedMsi.cs
. ./ops/msi/guard.ps1
class ProbeSession {
    [string[]] $Conditions
    [string] $Rollback
    [hashtable] $Sequence = @{SetSERVICEPRODUCT=1;AppSearch=2;FindRelatedProducts=3;SetExpectedImage=4;SetExpandableImage=5;LaunchConditions=6;CheckServiceIdle=7;InstallValidate=8}
    [hashtable] $Fields = @{}
    [int] $Calls
    [int] $Override = -1
    [string[]] ReadConditions() { return $this.Conditions }
    [string] ReadRollbackCondition() { return $this.Rollback }
    [string] ReadProductCode() { return '{53801DCE-E8EF-45E1-89A7-C35D988F48AD}' }
    [hashtable] ReadSequence() { return $this.Sequence }
    [void] SetProperty([string]$name, [string]$value) { $this.Fields[$name] = $value }
    [int] EvaluateCondition([string]$expression) {
        if ($expression -notmatch 'SERVICEPRODUCT' -or $expression -notmatch 'ExpectedImage') { throw 'Incomplete expression' }
        $this.Calls++
        if ($this.Override -ge 0) { return $this.Override }
        $p = $this.Fields
        if ($expression.StartsWith('Installed AND')) {
            return [int]($p.Installed -and $p.UPGRADINGPRODUCTCODE -and $p.REMOVE -eq 'ALL' -and
                $p.SERVICEPRODUCT -eq $this.ReadProductCode() -and $p.SERVICEACCOUNT -eq 'NT SERVICE\GourmelyPrint' -and
                $p.EXISTINGSERVICE -in $p.ExpectedImage,$p.ExpandableImage)
        }
        if (!$p.EXISTINGSERVICE) { return [int](!$p.SERVICEACCOUNT -and !$p.SERVICEPRODUCT) }
        return [int]($p.SERVICEPRODUCT -and $p.SERVICEPRODUCT -eq $p.WIX_UPGRADE_DETECTED -and
            $p.SERVICEACCOUNT -eq 'NT SERVICE\GourmelyPrint' -and $p.EXISTINGSERVICE -in $p.ExpectedImage,$p.ExpandableImage)
    }
}
$fake = [ProbeSession]::new()
$fake.Conditions = @($product.Condition | ForEach-Object { $_.InnerText.Trim() })
Assert-LinkedService $fake
Check ($fake.Calls -eq 10)
$fake.Override = 3
Reject { Assert-LinkedService $fake }
Check ($fake.Calls -eq 11)
$fake.Override = -1
$fake.Sequence['AppSearch'] = 1
Reject { Assert-LinkedService $fake }
$fake.Sequence['AppSearch'] = 2
$fake.Conditions = @($expected)
Reject { Assert-LinkedService $fake }
$fake.Conditions += 'SERVICEPRODUCT ' + ('x' * 250)
Reject { Assert-LinkedService $fake }
Check ($fake.Calls -eq 11)
$fake.Sequence += @{InstallInitialize=9;RemoveExistingProducts=10;RestartPreviousService=11;StopServices=12;DeleteServices=13}
$fake.Rollback = $restartWhen.InnerText
Assert-LinkedRollback $fake
$fake.Override = 1
Reject { Assert-LinkedRollback $fake }
$fake.Override = -1
foreach ($invalid in 9,10,12,13) {
    $fake.Sequence['RestartPreviousService'] = $invalid
    Reject { Assert-LinkedRollback $fake }
}
