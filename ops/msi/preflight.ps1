# Dot-source from the hosted workflow root, before building either real executable.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
. ./candidate/ops/lab-handover.ps1
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows
. ./candidate/ops/msi/checks.ps1
# Let Tauri fetch its pinned WiX toolset and
# check the service template against an isolated, inert PE.
$probe = Join-Path $env:RUNNER_TEMP 'wix-probe'
$env:CARGO_TARGET_DIR = $probe
$probeBin = Join-Path $probe 'release'
New-Item -ItemType Directory -Path $probeBin -Force | Out-Null
$compiler = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
Push-Location $probeBin
'class Probe { static int Main(string[] a) { if (a.Length == 1 && a[0] == "wait-for-interlock") System.Threading.Thread.Sleep(180000); if (a.Length == 1 && a[0] == "wait-for-eof") System.Console.In.ReadToEnd(); return 1; } }' | Set-Content -LiteralPath 'Probe.cs' -Encoding ascii
& $compiler /nologo /out:print-bridge.exe Probe.cs
$stub = (Get-Item -LiteralPath 'print-bridge.exe').FullName
Pop-Location
$config = Join-Path $env:RUNNER_TEMP 'legacy.json'
'{"bundle":{"createUpdaterArtifacts":false}}' | Set-Content $config -Encoding utf8NoBOM
Push-Location legacy
npm ci
npm run tauri -- bundle --bundles msi --config "$config"
Pop-Location
$inert = @(Get-ChildItem "$probe/release/bundle/msi/*.msi")
if ($inert.Count -ne 1) { throw 'Expected one inert package' }
Copy-Item -LiteralPath $inert[0].FullName -Destination (Join-Path $probe 'legacy.msi')
$wix = Resolve-LabWix (Join-Path $env:LOCALAPPDATA 'tauri')
Write-Host "Tauri WiX compiler: $(Get-LabFileVersion (Join-Path $wix 'candle.exe'))"
Push-Location candidate
./ops/msi/build.ps1 -Wix $wix -Exe $stub -OutputDirectory $probe
./ops/msi/conditions.ps1 -Path (Join-Path $probe 'service.msi')
Pop-Location
