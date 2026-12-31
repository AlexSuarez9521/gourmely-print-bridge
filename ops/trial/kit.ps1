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

# Only for new files in the exclusive staging or plan directory. The owner
# of a new file comes from the creating token, not the parent directory.
function New-TrialFileAcl {
    $private=[Security.AccessControl.FileSecurity]::new()
    $private.SetSecurityDescriptorSddlForm('O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)')
    return $private
}
function Protect-TrialFile([string]$Path) {
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected kit file.' }
    Set-Acl -LiteralPath $Path -AclObject (New-TrialFileAcl) -ErrorAction Stop
    Assert-PrivatePath $Path
}

function Assert-TrialKit([string]$Expected, [ValidateSet('install','remove','restore')][string]$Phase='install') {
    if ($PSScriptRoot -ne 'C:\Program Files\GourmelyPrint Trial' -or $PSVersionTable.PSEdition -ne 'Desktop' -or
        ![Environment]::Is64BitProcess -or $Expected -notmatch '^[a-fA-F0-9]{64}$') { throw 'Use only the staged kit.' }
    Assert-PrivatePath $PSScriptRoot
    Assert-TrialInventory $PSScriptRoot $Expected $Phase
}

function Assert-TrialInventory($Root,$Expected,$Phase) {
    $files = @('channel.ps1','clock.ps1','desktop.ps1','flow.ps1','history.ps1','kit.ps1','legacy-image.sha256','legacy.msi','return.ps1','service.msi','stage.ps1','trial.ps1')
    # The independently supplied kit digest binds every entry in fixed order.
    # On recovery, don't require quarantined files that have no role left.
    $index=Join-Path $Root 'inventory.sha256'
    Assert-PrivatePath $index
    $hashes=[IO.File]::ReadAllLines($index)
    if ($hashes.Count -ne $files.Count -or ($hashes -cnotmatch '^[0-9A-F]{64}$')) { throw 'Invalid kit inventory.' }
    $sha=[Security.Cryptography.SHA256]::Create()
    try {
        $digest=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes(($hashes -join '')))).Replace('-','')
        if ($digest -ne $Expected) { throw 'Changed kit inventory.' }
    } finally { $sha.Dispose() }
    for ($i=0; $i -lt $files.Count; $i++) {
        $file=$files[$i]
        if ($Phase -ne 'install' -and $file -in @('channel.ps1','stage.ps1','trial.ps1')) { continue }
        if ($Phase -eq 'restore' -and $file -eq 'service.msi') { continue }
        $path=Join-Path $Root $file
        Assert-PrivatePath $path
        if ((Get-FileHash -Algorithm SHA256 -LiteralPath $path -ErrorAction Stop).Hash -cne $hashes[$i]) {
            throw 'Changed kit file.'
        }
    }
}

# Never serialize exception messages, command lines, accounts, paths or health data.
# A diagnostic error must not block restoration, even on a full disk.
function Write-TrialDiagnostic([string]$Stage,$Failure=$null) {
    try {
        $ErrorActionPreference='Stop'
        if ($Stage -notin @('probe-session','probe-process','probe-owner','probe-image','probe-listener',
            'probe-health','probe-stable','task-read','task-principal','task-register','task-info','task-start',
            'task-cleanup','already-requested','wait-listener','wait-process','wait-signin','preflight',
            'health','verify-again','machine','history','verified','clock')) { return }
        Assert-PrivatePath $PSScriptRoot
        $path=Join-Path $PSScriptRoot 'return.log'
        if (![IO.File]::Exists($path)) {
            [IO.File]::Open($path,'CreateNew','Write','None').Dispose()
            Protect-TrialFile $path
        }
        Assert-PrivatePath $path
        $line=0; $hr=0
        if ($Failure -is [Management.Automation.ErrorRecord]) {
            $line=[int]$Failure.InvocationInfo.ScriptLineNumber
            $hr=[int]$Failure.Exception.HResult
        }
        $row=[datetime]::UtcNow.ToString('o') + " $Stage line=$line hr=$hr" + [Environment]::NewLine
        $bytes=[Text.Encoding]::ASCII.GetBytes($row)
        $stream=[IO.File]::Open($path,'Open','Write','Read')
        try {
            if ($stream.Length + $bytes.Length -gt 65536) { return }
            $stream.Position=$stream.Length
            $stream.Write($bytes,0,$bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
    } catch { return }
}

function Test-TrialMark($name) { Test-Path -LiteralPath (Join-Path $PSScriptRoot $name) -PathType Leaf }
function Set-TrialMark($name) {
    $path=Join-Path $PSScriptRoot $name
    $file=[IO.File]::Open($path,'OpenOrCreate','Write','None')
    try { $file.Flush($true) } finally { $file.Dispose() }
}
function Open-TrialGate { [IO.File]::Open((Join-Path $PSScriptRoot 'transition.lock'),'OpenOrCreate','ReadWrite','None') }
function Open-TrialLaunchGate { [IO.File]::Open((Join-Path $PSScriptRoot 'launch.lock'),'OpenOrCreate','ReadWrite','None') }
function Get-TrialTicks { [datetime]::UtcNow.Ticks }
function Save-TrialPlan($value) {
    $file=[IO.File]::Open((Join-Path $PSScriptRoot 'plan.tmp'),'CreateNew','Write','None')
    try {
        $bytes=[Text.Encoding]::UTF8.GetBytes(($value | ConvertTo-Json -Compress -Depth 4))
        $file.Write($bytes,0,$bytes.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
    Protect-TrialFile (Join-Path $PSScriptRoot 'plan.tmp')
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
        if ($versions[0] -match '^0\.2\.\d+(\.0)?$') { return 'service' }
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
function Invoke-TrialMsi([ValidateSet('install','remove','restore')]$operation,$LaunchGate=$null) {
    Assert-TrialKit $KitHash -Phase $operation
    $package=if ($operation -eq 'restore') { 'legacy.msi' } else { 'service.msi' }
    $verb=if ($operation -eq 'remove') { '/x' } else { '/i' }
    $msi=Join-Path $PSScriptRoot $package
    $arguments=$verb + ' "' + $msi + '" /qn /norestart'
    $p=Start-Process -FilePath 'C:\Windows\System32\msiexec.exe' -ArgumentList $arguments -PassThru
    # A suspended waiter must not hold the launch lease. The caller also
    # disposes it on error. The real MSI client remains visible to the clock.
    if ($LaunchGate) { $LaunchGate.Dispose() }
    try {
        if (!$p.WaitForExit(120000)) { throw 'MSI timeout. Do not kill Windows Installer.' }
        # 3010 on removal: the product is gone and an open window only defers
        # deleting its old image. Anything else, or on another phase, is a failure.
        if ($p.ExitCode -ne 0 -and !($operation -eq 'remove' -and $p.ExitCode -eq 3010)) {
            throw "MSI $operation failed: $($p.ExitCode)"
        }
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
    $clients=@(Get-CimInstance Win32_Process -Filter "Name='msiexec.exe'" -Property ProcessId,ExecutablePath -ErrorAction Stop)
    $images=@('C:\Windows\System32\msiexec.exe','C:\Windows\SysWOW64\msiexec.exe')
    # Ignore unrelated namesakes. An unreadable client is not proof of idle.
    if ($engine.Count -ne 1 -or ($clients | Where-Object {
            $_.ProcessId -ne $engine[0].ProcessId -and (!$_.ExecutablePath -or $_.ExecutablePath -in $images)
        }) -or
        (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\InProgress' -ErrorAction Stop)) {
        throw 'Windows Installer has not settled. Leave the clock armed.'
    }
}
