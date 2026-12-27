$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Join-Path $PSScriptRoot '../ops/virtual'
foreach ($script in 'Start','Undo') {
    $null = [scriptblock]::Create([IO.File]::ReadAllText((Join-Path $root "$script.ps1")))
}
$refs = @('System.dll','System.Core.dll','System.ServiceProcess.dll')
if ($PSVersionTable.PSEdition -eq 'Core') {
    $refs = @(Get-ChildItem "$PSHOME/ref/*.dll" | ForEach-Object FullName) + [System.ServiceProcess.ServiceBase].Assembly.Location
}
Add-Type -Path "$root/Probe.cs" -ReferencedAssemblies $refs
$id = 'GmlyVirtual' + ('a' * 32)
if (![VirtualProbe]::Safe($id,$id,$id,'Generic / Text Only')) { throw 'valid binding refused' }
foreach ($other in @('Physical',"$id,usb",'\\host\share','GmlyVirtual','')) {
    if ([VirtualProbe]::Safe($id,$id,$other,'Generic / Text Only') -or
        [VirtualProbe]::Safe($id,$other,$id,'Generic / Text Only') -or
        [VirtualProbe]::Safe($other,$other,$other,'Generic / Text Only')) { throw 'unsafe binding' }
}
if ([VirtualProbe]::Safe($id,$id,$id,'Unknown')) { throw 'unknown driver' }
$rows = 1..10 | ForEach-Object { [VirtualProbe]::Marker($_) }
if (($rows | Sort-Object -Unique).Count -ne 10 -or $rows[9] -cne "PRUEBA - NO PREPARAR 10`n") { throw 'markers' }
foreach ($flags in @(0,4,256,4096,130,132,144,160,192,384)) {
    if ([VirtualProbe]::Positive($flags)) { throw 'false positive' }
}
if (![VirtualProbe]::Positive(128)) { throw 'lost confirmation' }
Write-Output 'virtual controls verified'
# Evaluate only the timing and finalizer blocks, never setup or printer actions.
$source = [IO.File]::ReadAllText((Join-Path $root 'Start.ps1'))
$tree = [scriptblock]::Create($source).Ast
$timing = $tree.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-Quiet' }, $true)
$outer = $tree.EndBlock.Statements[-1]
$cleanup = $outer.Finally.Extent.Text
$stub = $cleanup.Replace('& "$PSScriptRoot\Undo.ps1"', '$script:called = $true')
if ($stub -eq $cleanup) { throw 'Missing unconditional undo' }
$script:called = $false
$controller = [pscustomobject]@{}
$controller | Add-Member -MemberType ScriptMethod -Name Dispose -Value { throw 'forced close failure' }
try { & ([scriptblock]::Create($stub.Substring(1,$stub.Length-2))) } catch {}
if (!$script:called) { throw 'Close failure skipped undo' }
if (!$timing) { throw 'Missing quiet period' }
. ([scriptblock]::Create($timing.Extent.Text))
if ((Test-Quiet 45000 44999 41000) -or (Test-Quiet 44800 41000 43500) -or
    (Test-Quiet 5000 -1 0) -or !(Test-Quiet 6000 4000 3900) -or
    (Test-Quiet 45000 1000 1200)) { throw 'Quiet period did not fail closed' }
