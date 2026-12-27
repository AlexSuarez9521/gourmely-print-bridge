#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# Windows PowerShell 5.1 may not have loaded the service types in a fresh shell.
Add-Type -AssemblyName System.ServiceProcess -ErrorAction Stop
$null = [System.ServiceProcess.ServiceController]
function Remove-Staging($Partial) {
    [IO.File]::Delete($Partial)
}
function Assert-Owner([string]$Marker,[string]$Hash) {
    if ($Marker -cnotmatch '\AGmlyReadProbe/v1:[a-fA-F0-9]{64}\z' -or
        ($Hash -and $Marker -ine ("GmlyReadProbe/v1:" + $Hash))) {
        throw 'Missing or mismatched probe owner'
    }
}
function Assert-Service($Instance,$Expected) {
    if ($Instance.PathName -cne ('"' + $Expected + '"') -or $Instance.StartName -ine 'NT AUTHORITY\LocalService') {
        throw 'Unexpected service binding'
    }
}
if (![Environment]::Is64BitProcess) { throw 'Use x64 PowerShell' }
$dir = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GmlyReadProbe'
$exe = Join-Path $dir 'Inspect.exe'
$part = Join-Path $dir 'Inspect.part'
$stamp = Join-Path $dir 'owner.txt'
$result = Join-Path $dir 'outcome.txt'
$name = 'GmlyReadProbe'
$filter = "Name='$name'"
$svc = Get-CimInstance Win32_Service -Filter $filter
if (!(Test-Path -LiteralPath $dir)) {
    if ($svc) { throw 'Missing service directory' }
    Write-Output 'Already clean'
    return
}
foreach ($file in @((Get-Item -LiteralPath $dir -Force)) + @(Get-ChildItem -LiteralPath $dir -Force)) {
    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        ($file.FullName -notin $dir,$exe,$result,$stamp,$part)) { throw 'Unexpected probe files' }
}
if (!(Test-Path -LiteralPath $stamp -PathType Leaf)) { throw 'Missing probe marker' }
$digest = ''
if (Test-Path -LiteralPath $exe) { $digest = (Get-FileHash -Algorithm SHA256 -LiteralPath $exe).Hash }
Assert-Owner ([IO.File]::ReadAllText($stamp)) $digest
if ($svc) {
    Assert-Service $svc $exe
    if ($svc.State -ne 'Stopped') {
        $process = Get-Process -Id $svc.ProcessId -ErrorAction SilentlyContinue
        $control = [System.ServiceProcess.ServiceController]::new($name)
        try {
            if ($control.Status -ne 'StopPending') { $control.Stop() }
            $control.WaitForStatus('Stopped',[TimeSpan]::FromSeconds(15))
        } finally { $control.Dispose() }
        if ($process -and !$process.WaitForExit(5000)) { throw 'Service process still running' }
    }
    & "$env:SystemRoot\System32\sc.exe" delete $name | Out-Null
    if ($LASTEXITCODE) { throw 'Cannot delete temporary service' }
    for ($i=0; $i -lt 40 -and (Get-CimInstance Win32_Service -Filter $filter); $i++) {
        Start-Sleep -Milliseconds 250
    }
    if (Get-CimInstance Win32_Service -Filter $filter) { throw 'Service still present' }
}
Remove-Staging $part
[IO.File]::Delete($result)
[IO.File]::Delete($exe)
[IO.File]::Delete($stamp)
[IO.Directory]::Delete($dir, $false)
if ((Test-Path -LiteralPath $dir) -or (Get-CimInstance Win32_Service -Filter $filter)) {
    throw 'Cleanup incomplete'
}
Write-Output 'Inspector removed'
