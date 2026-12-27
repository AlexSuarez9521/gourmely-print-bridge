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

function Get-LabFileVersion([string]$Path) {
    $v = [Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    return "$($v.FileMajorPart).$($v.FileMinorPart).$($v.FileBuildPart).$($v.FilePrivatePart)"
}

function Resolve-LabWix([string]$ToolsRoot) {
    $found = @(Get-ChildItem -LiteralPath $ToolsRoot -Recurse -File -Filter candle.exe -ErrorAction Stop)
    if ($found.Count -ne 1) { throw "Expected one WiX compiler in the Tauri cache, found $($found.Count)" }
    $directory = $found[0].DirectoryName
    foreach ($file in @('light.exe', 'WixUtilExtension.dll')) {
        if (!(Test-Path -LiteralPath (Join-Path $directory $file) -PathType Leaf)) {
            throw "Incomplete WiX cache: missing $file"
        }
    }
    foreach ($tool in @('candle.exe', 'light.exe')) {
        $version = Get-LabFileVersion (Join-Path $directory $tool)
        if ($version -cne '3.14.1.8722') { throw "Unexpected $tool version $version" }
    }
    return $directory
}
