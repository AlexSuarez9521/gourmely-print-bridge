# Only in the disposable lab. A second MSI version, not a new application
# build. Neither its fault injector nor the probe package is ever uploaded.
param([Parameter(Mandatory)][string]$Wix, [Parameter(Mandatory)][string]$Exe)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../lab-handover.ps1"
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows
$root = $env:RUNNER_TEMP
$thisVersion = (Get-Content "$PSScriptRoot/../../src-tauri/tauri.conf.json" -Raw | ConvertFrom-Json).version
$nextVersion = $thisVersion -replace '\d+$', ([int]$thisVersion.Split('.')[2] + 1)
$source = Join-Path $root 'next.wxs'
$obj = Join-Path $root 'next.wixobj'
$util = Join-Path $Wix 'WixUtilExtension.dll'
[xml]$xml = Get-Content "$PSScriptRoot/service.wxs" -Raw
$ca = $xml.CreateElement('CustomActionRef', $xml.DocumentElement.NamespaceURI)
$ca.SetAttribute('Id','WixFailWhenDeferred')
[void]$xml.Wix.Product.AppendChild($ca)
$xml.Save($source)
& "$Wix/candle.exe" -arch x64 -ext $util "-dVersion=$nextVersion" "-dExe=$Exe" -out $obj $source
if ($LASTEXITCODE) { throw 'Next MSI did not compile' }
& "$Wix/light.exe" -ext $util -out (Join-Path $root 'next.msi') $obj
if ($LASTEXITCODE) { throw 'Next MSI did not link' }
