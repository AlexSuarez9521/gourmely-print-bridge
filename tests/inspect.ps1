$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Join-Path $PSScriptRoot '../ops/inspect'
$refs = @('System.dll','System.Core.dll','System.ServiceProcess.dll')
if ($PSVersionTable.PSEdition -eq 'Core') {
    $refs = @(Get-ChildItem "$PSHOME/ref/*.dll" | ForEach-Object FullName) + [System.ServiceProcess.ServiceBase].Assembly.Location
}
Add-Type -Path "$root/Inspect.cs" -ReferencedAssemblies $refs
if (![QueueInspector]::Local('Local alias-1')) { throw 'valid alias refused' }
foreach ($alias in '',' ','.','..','\\machine\remote','host/remote','localhost:9010','name,job 1',"line`nfeed") {
    if ([QueueInspector]::Local($alias)) { throw 'unsafe alias' }
}
$start = [scriptblock]::Create([IO.File]::ReadAllText("$root/Start.ps1"))
$undo = [scriptblock]::Create([IO.File]::ReadAllText("$root/Undo.ps1"))
$guard = $undo.Ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-Service'},$true)
. ([scriptblock]::Create($guard.Extent.Text))
$bound = [pscustomobject]@{PathName='"C:\lab\Inspect.exe"';StartName='NT AUTHORITY\LocalService'}
Assert-Service $bound 'C:\lab\Inspect.exe'
foreach ($field in 'PathName','StartName') {
    $wrong = $bound.PSObject.Copy()
    $wrong.$field = 'other'
    try { Assert-Service $wrong 'C:\lab\Inspect.exe'; throw 'unsafe cleanup' }
    catch { if ($_.Exception.Message -ne 'Unexpected service binding') { throw } }
}
foreach ($pair in @(@($start,'Assert-Outcome'),@($undo,'Assert-Owner'))) {
    $fn = $pair[0].Ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $pair[1]},$true)
    if (!$fn) { throw "Missing $($pair[1]) guard" }
    . ([scriptblock]::Create($fn.Extent.Text))
}
$valid = Assert-Outcome 47 '47 opened not-listed'
if (($valid -join '|') -cne 'LocalService session 0|A opened|B not-listed') { throw 'Incorrect response' }
foreach ($bad in '48 opened opened','47 unknown','47 opened not-listed injected', "47 opened opened`n") {
    try { Assert-Outcome 47 $bad; throw 'unsafe evidence' }
    catch { if ($_.Exception.Message -ne 'No valid inspection result') { throw } }
}
$hash = 'a' * 64
Assert-Owner ('GmlyReadProbe/v1:' + $hash) $hash
foreach ($wrong in '', 'other', ('GmlyReadProbe/v1:' + ('b' * 64))) {
    try { Assert-Owner $wrong $hash; throw 'unsafe removal' }
    catch { if ($_.Exception.Message -ne 'Missing or mismatched probe owner') { throw } }
}
$stage = $start.Ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Stage-Inspector'},$true)
if (!$stage) { throw 'Missing staging guard' }
. ([scriptblock]::Create($stage.Extent.Text))
$discard = $undo.Ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-Staging'},$true)
if (!$discard) { throw 'Missing discard guard' }
. ([scriptblock]::Create($discard.Extent.Text))
$fixture = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $fixture
$part = Join-Path $fixture 'Inspect.part'
$exe = Join-Path $fixture 'Inspect.exe'
try {
    $inputFile = "$root/Inspect.cs"
    try { Stage-Inspector $inputFile $part $exe $hash; throw 'corrupt copy accepted' }
    catch { if ($_.Exception.Message -ne 'Staged hash mismatch') { throw } }
    if (Test-Path -LiteralPath $exe) { throw 'corrupt executable published' }
    Remove-Staging $part
    if (Test-Path -LiteralPath $part) { throw 'corrupt copy left behind' }
    [IO.File]::WriteAllText($part,'partial')
    Remove-Staging $part
    if (Test-Path -LiteralPath $part) { throw 'partial copy left behind' }
    $good = (Get-FileHash -Algorithm SHA256 -LiteralPath $inputFile).Hash
    Stage-Inspector $inputFile $part $exe $good
    if (Test-Path -LiteralPath $part) { throw 'verified copy left behind' }
    Assert-Owner ('GmlyReadProbe/v1:' + $good) (Get-FileHash -Algorithm SHA256 -LiteralPath $exe).Hash
} finally {
    [IO.File]::Delete($part)
    [IO.File]::Delete($exe)
    [IO.Directory]::Delete($fixture,$false)
}
Write-Output 'inspection controls passed'
