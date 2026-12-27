#Requires -RunAsAdministrator
param(
    [Parameter(Mandatory=$true)][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$Sha256,
    [Parameter(Mandatory=$true)][ValidateNotNullOrEmpty()][string]$QueueA,
    [Parameter(Mandatory=$true)][ValidateNotNullOrEmpty()][string]$QueueB
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# Windows PowerShell 5.1 may not have loaded the service types in a fresh shell.
Add-Type -AssemblyName System.ServiceProcess -ErrorAction Stop
$null = [System.ServiceProcess.ServiceController]
if (![Environment]::Is64BitProcess) { throw 'Use x64 PowerShell' }
$dir = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GmlyReadProbe'
$service = 'GmlyReadProbe'
$exe = Join-Path $dir 'Inspect.exe'
$part = Join-Path $dir 'Inspect.part'
$stamp = Join-Path $dir 'owner.txt'
$result = Join-Path $dir 'outcome.txt'
$source = Join-Path $PSScriptRoot 'Inspect.exe'
if ((Get-FileHash -Algorithm SHA256 -LiteralPath $source).Hash -ine $Sha256) { throw 'Hash mismatch' }
if ((Test-Path -LiteralPath $dir) -or (Get-CimInstance Win32_Service -Filter "Name='$service'")) {
    throw 'Occupied probe resources'
}
if ($QueueA -eq $QueueB) { throw 'Two different local aliases required' }

function Stage-Inspector($Source,$Partial,$Destination,$Expected) {
    # A short copy can never occupy the service path or fail the owner's digest check.
    [IO.File]::Copy($Source,$Partial)
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Partial).Hash -ine $Expected) { throw 'Staged hash mismatch' }
    [IO.File]::Move($Partial,$Destination)
}
function Assert-Outcome([uint32]$ExpectedPid,[string]$Value) {
    $state = '(opened|not-listed|visible-not-opened|invalid|unknown)'
    if ($Value -cnotmatch ("\A$ExpectedPid $state $state\z")) { throw 'No valid inspection result' }
    Write-Output 'LocalService session 0'
    Write-Output "A $($Matches[1])"
    Write-Output "B $($Matches[2])"
}

$controller = $null
$null = New-Item -ItemType Directory -Path $dir
try {
    [IO.File]::WriteAllText($stamp,('GmlyReadProbe/v1:' + $Sha256))
    Stage-Inspector $source $part $exe $Sha256
    $account = 'NT AUTHORITY\LocalService'
    $cmd = 'create ' + $service + ' binPath= "\"' + $exe + '\"" start= demand obj= "' + $account + '"'
    $sc = Start-Process -FilePath "$env:SystemRoot\System32\sc.exe" -ArgumentList $cmd -Wait -PassThru -NoNewWindow
    if ($sc.ExitCode) { throw 'Cannot register temporary service' }
    # Add the service SID to the restricted account; grant write on one file only.
    & "$env:SystemRoot\System32\sc.exe" sidtype $service unrestricted | Out-Null
    if ($LASTEXITCODE) { throw 'Service identity unavailable' }
    [IO.File]::WriteAllText($result,'')
    $sid = ([Security.Principal.NTAccount]::new("NT SERVICE\$service")).Translate([Security.Principal.SecurityIdentifier])
    $acl = Get-Acl -LiteralPath $result
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'Write','Allow'))
    Set-Acl -LiteralPath $result -AclObject $acl

    $controller = [System.ServiceProcess.ServiceController]::new($service)
    $controller.Start([string[]]@($QueueA,$QueueB))
    $controller.WaitForStatus('Running',[TimeSpan]::FromSeconds(15))
    $svc = Get-CimInstance Win32_Service -Filter "Name='$service'"
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$($svc.ProcessId)"
    $owner = Invoke-CimMethod -InputObject $proc -MethodName GetOwnerSid
    if ($svc.PathName -cne ('"' + $exe + '"') -or $owner.Sid -ne 'S-1-5-19' -or $proc.SessionId -ne 0) {
        throw 'Wrong identity or session'
    }
    $value = ''
    for ($i = 0; $i -lt 120; $i++) {
        try { $value = [IO.File]::ReadAllText($result) } catch [IO.IOException] { $value = '' }
        if ($value) { break }
        Start-Sleep -Milliseconds 250
    }
    Assert-Outcome $proc.ProcessId $value
} catch {
    Write-Warning "Inspection failed at line $($_.InvocationInfo.ScriptLineNumber) code=$($_.Exception.HResult)"
    throw
} finally {
    try { if ($controller) { $controller.Dispose() } }
    finally { & "$PSScriptRoot\Undo.ps1" }
}
