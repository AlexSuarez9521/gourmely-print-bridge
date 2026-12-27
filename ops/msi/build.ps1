# Standalone WiX 3 packaging only. Does not install, sign, or publish anything.
param(
    [Parameter(Mandatory)][string]$Wix,
    [Parameter(Mandatory)][string]$Exe,
    [Parameter(Mandatory)][string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
$version = (Get-Content "$PSScriptRoot/../../src-tauri/tauri.conf.json" -Raw | ConvertFrom-Json).version
if ($version -notmatch '^\d+\.\d+\.\d+$' -or !(Test-Path -LiteralPath $Exe -PathType Leaf)) {
    throw 'Expected a built Windows executable and numeric MSI version'
}
$obj = Join-Path $OutputDirectory service.wixobj
$msi = Join-Path $OutputDirectory service.msi
$util = Join-Path $Wix WixUtilExtension.dll
& "$Wix/candle.exe" -arch x64 -ext $util "-dVersion=$version" "-dExe=$Exe" -out $obj "$PSScriptRoot/service.wxs"
if ($LASTEXITCODE) { throw 'WiX compilation failed' }
& "$Wix/light.exe" -ext $util -out $msi $obj
if ($LASTEXITCODE) { throw 'WiX linking failed' }
Get-FileHash $msi
