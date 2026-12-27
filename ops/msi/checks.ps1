# A generic 1603 is not proof of the busy-process interlock.
function Assert-Transaction($Code, $ExpectBusy, $Log) {
    if ($ExpectBusy) {
        if ($Code -ne 1603 -or $Log -notmatch 'BlockBusy\. Return value 3\.') {
            throw "Expected BlockBusy refusal, got MSI status $Code"
        }
    } elseif ($Code -ne 0) {
        throw "MSI failed or requested reboot: $Code"
    }
}

function Resolve-LabWix([string]$ToolsRoot) {
    $found = @(Get-ChildItem -LiteralPath $ToolsRoot -Recurse -File -Filter candle.exe -ErrorAction Stop)
    if ($found.Count -ne 1) { throw "Expected one WiX compiler in the private cache, found $($found.Count)" }
    $directory = $found[0].DirectoryName
    foreach ($file in @('light.exe', 'WixUtilExtension.dll')) {
        if (!(Test-Path -LiteralPath (Join-Path $directory $file) -PathType Leaf)) {
            throw "Incomplete WiX cache: missing $file"
        }
    }
    return $directory
}
