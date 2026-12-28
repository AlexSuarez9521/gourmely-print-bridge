# Fixed paths only. Neither executable nor script is taken from operator data.
function Assert-PrivatePath([string]$Path) {
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected link in the kit.' }
    $acl=Get-Acl -LiteralPath $Path -ErrorAction Stop
    $sid=[Security.Principal.SecurityIdentifier]
    $allowed=@('S-1-5-18','S-1-5-32-544')
    if ($acl.GetOwner($sid).Value -notin $allowed) { throw 'Unexpected kit owner.' }
    $seen=@()
    foreach ($rule in $acl.GetAccessRules($true,$true,$sid)) {
        if ($rule.IdentityReference.Value -notin $allowed -or $rule.AccessControlType -ne 'Allow' -or
            $rule.FileSystemRights -ne 'FullControl') { throw 'Unsafe trial permissions.' }
        $seen += $rule.IdentityReference.Value
    }
    if ($allowed[0] -notin $seen -or $allowed[1] -notin $seen -or
        ($item.PSIsContainer -and !$acl.AreAccessRulesProtected)) { throw 'Missing protected access.' }
}

function Assert-TrialKit([string]$Expected) {
    if ($PSScriptRoot -ne 'C:\Program Files\GourmelyPrint Trial' -or $PSVersionTable.PSEdition -ne 'Desktop' -or
        ![Environment]::Is64BitProcess -or $Expected -notmatch '^[a-fA-F0-9]{64}$') { throw 'Use only the staged kit.' }
    Assert-PrivatePath $PSScriptRoot
    $files = @('channel.ps1','clock.ps1','desktop.ps1','flow.ps1','history.ps1','kit.ps1','legacy-image.sha256','legacy.msi','return.ps1','service.msi','stage.ps1','trial.ps1')
    $hashes=foreach ($file in $files) {
        $path=Join-Path $PSScriptRoot $file
        Assert-PrivatePath $path
        (Get-FileHash -Algorithm SHA256 -LiteralPath $path -ErrorAction Stop).Hash
    }
    $sha=[Security.Cryptography.SHA256]::Create()
    try {
        $digest=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes(($hashes -join '')))).Replace('-','')
        if ($hashes.Count -ne $files.Count -or $digest -ne $Expected) { throw 'Changed kit.' }
    } finally { $sha.Dispose() }
}

function Test-TrialMark($name) { Test-Path -LiteralPath (Join-Path $PSScriptRoot $name) -PathType Leaf }
function Set-TrialMark($name) {
    $path=Join-Path $PSScriptRoot $name
    $file=[IO.File]::Open($path,'OpenOrCreate','Write','None')
    try { $file.Flush($true) } finally { $file.Dispose() }
}
function Open-TrialGate { [IO.File]::Open((Join-Path $PSScriptRoot 'transition.lock'),'OpenOrCreate','ReadWrite','None') }
function Get-TrialTicks { [datetime]::UtcNow.Ticks }
function Save-TrialPlan($value) {
    $file=[IO.File]::Open((Join-Path $PSScriptRoot 'plan.tmp'),'CreateNew','Write','None')
    try {
        $bytes=[Text.Encoding]::UTF8.GetBytes(($value | ConvertTo-Json -Compress -Depth 4))
        $file.Write($bytes,0,$bytes.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
    [IO.File]::Move((Join-Path $PSScriptRoot 'plan.tmp'),(Join-Path $PSScriptRoot 'plan.json'))
}
function Read-TrialPlan {
    $path=Join-Path $PSScriptRoot 'plan.json'
    Assert-PrivatePath $path
    $record=[IO.File]::ReadAllText($path) | ConvertFrom-Json
    if ([guid]$record.Id -eq [guid]::Empty -or $record.Desktop.Sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$' -or
        $record.Desktop.Hash -notmatch '^[a-f0-9]{64}$' -or [long]$record.Deadline -le [long]$record.Boot) {
        throw 'Invalid return plan.'
    }
    $record
}
function Get-TrialEdition {
    $versions=@(foreach ($item in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction Stop) {
        if ($item.GetValue('DisplayName') -eq 'GourmelyPrint Bridge') { $item.GetValue('DisplayVersion') }
    })
    if (!$versions.Count) {
        Assert-NoPrintService
        if (Test-Path -LiteralPath 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe') { throw 'Unregistered bridge.' }
        return 'absent'
    }
    if ($versions.Count -eq 1) {
        if ($versions[0] -in @('0.1.9','0.1.9.0')) { return 'legacy' }
        if ($versions[0] -in @('0.2.0','0.2.0.0')) { return 'service' }
    }
    throw 'Unknown or duplicate product registration.'
}
function Get-PreviousCashier {
    $key='HKLM:\SOFTWARE\GourmelyPrint\Migration'
    if (Test-Path -LiteralPath $key) { (Get-Item -LiteralPath $key).GetValue('PreviousPrincipal') }
}
function Assert-PreviousCashier($who) { if ((Get-PreviousCashier) -cne $who) { throw 'Unexpected migration identity.' } }
function Assert-PreviousRestored {
    Assert-NoPrintService
    if (Get-PreviousCashier) { throw 'Migration still active.' }
}
function Invoke-TrialMsi([ValidateSet('install','remove','restore')]$operation) {
    Assert-TrialKit $KitHash
    $package=if ($operation -eq 'restore') { 'legacy.msi' } else { 'service.msi' }
    $verb=if ($operation -eq 'remove') { '/x' } else { '/i' }
    $msi=Join-Path $PSScriptRoot $package
    $arguments=$verb + ' "' + $msi + '" /qn /norestart'
    $p=Start-Process -FilePath 'C:\Windows\System32\msiexec.exe' -ArgumentList $arguments -PassThru
    try {
        if (!$p.WaitForExit(120000)) { throw 'MSI timeout. Do not kill Windows Installer.' }
        if ($p.ExitCode -ne 0) { throw "MSI $operation failed: $($p.ExitCode)" }
    } finally { $p.Dispose() }
}

function Wait-TrialService {
    for ($i=0; $i -lt 15; $i++) {
        $health=$null
        try { $health=Get-TrialHealth } catch { }
        if ($health -and $health.Paired -and $health.HistoryOk -and $health.Connected) { return }
        Start-Sleep -Seconds 1
    }
    throw 'No healthy and connected service.'
}

function Assert-ReturnImage([string]$Expected) {
    # The verified kit binds the digest of the original MSI to the image
    # extracted from that exact MSI, independently of this computer.
    $pair=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'legacy-image.sha256')).Trim()
    if ($pair -notmatch '^([0-9a-f]{64}) ([0-9a-f]{64})$') { throw 'Missing recovery image proof.' }
    $msi=(Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'legacy.msi') -Algorithm SHA256).Hash
    if ($msi -ne $Matches[1] -or $Expected -ne $Matches[2]) { throw 'Recovery image differs from the running desktop.' }
}

function Assert-InstallerIdle {
    # Include clients from other sessions, even when the original caller died.
    # The Windows Installer service itself can stay running between transactions.
    $engine=@(Get-CimInstance Win32_Service -Filter "Name='msiserver'" -Property ProcessId -ErrorAction Stop)
    $clients=@(Get-CimInstance Win32_Process -Filter "Name='msiexec.exe'" -Property ProcessId -ErrorAction Stop)
    if ($engine.Count -ne 1 -or ($clients | Where-Object { $_.ProcessId -ne $engine[0].ProcessId }) -or
        (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\InProgress' -ErrorAction Stop)) {
        throw 'Windows Installer has not settled. Leave the clock armed.'
    }
}
