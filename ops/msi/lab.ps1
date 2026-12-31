# Disposable hosted runner only. No external station, printer or spool requests.
param([switch]$BusyOnly)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../lab-handover.ps1"
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows
. "$PSScriptRoot/checks.ps1"
$thisVersion = (Get-Content "$PSScriptRoot/../../src-tauri/tauri.conf.json" -Raw | ConvertFrom-Json).version
$nextVersion = $thisVersion -replace '\d+$', ([int]$thisVersion.Split('.')[2] + 1)
. "$PSScriptRoot/upgrade.ps1"
. "$PSScriptRoot/../trial/channel.ps1"

$packages = if ($BusyOnly) { Join-Path $env:RUNNER_TEMP 'wix-probe' } else { $env:RUNNER_TEMP }
$serviceMsi = Join-Path $packages 'service.msi'
$tried = (Get-FileHash $serviceMsi -Algorithm SHA256).Hash
Write-Host "MSI SHA256 before first install: $tried"
$exe = Join-Path $env:ProgramFiles 'GourmelyPrint Bridge\print-bridge.exe'
$data = Join-Path $env:ProgramData 'GourmelyPrint'
$updates = Join-Path $env:ProgramData 'GourmelyPrint.Updates'
$config = Join-Path $data 'config.json'
$checkpoint = 'HKLM:\SOFTWARE\GourmelyPrint\Migration'
$account = 'NT SERVICE\GourmelyPrint'

function Previous {
    if (Test-Path $checkpoint) { (Get-Item $checkpoint).GetValue('PreviousPrincipal') }
}
function Service { Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'" }
function AclSnapshot { (Get-Acl $data).Sddl + '|' + (Get-Acl $config).Sddl }
function Registered {
    foreach ($key in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall') {
        if ($key.GetValue('DisplayName') -eq 'GourmelyPrint Bridge') { $key.GetValue('DisplayVersion') }
    }
}
function Assert-Version($expected) {
    $versions = @(Registered)
    if ($versions.Count -ne 1 -or $versions[0] -notin @($expected, "$expected.0")) {
        throw "Expected exactly one registered product ($expected); found $versions"
    }
}
function Assert-Absent {
    if ((Registered) -or (Service) -or (Test-Path $exe) -or (Previous) -or
        (Get-Process print-bridge,engine-a,engine-b -ErrorAction SilentlyContinue) -or
        (Get-NetTCPConnection -LocalPort 8181 -State Listen -ErrorAction SilentlyContinue)) {
        throw 'Existing bridge, service, listener or checkpoint'
    }
}

function Transaction($package, [switch]$Remove, [switch]$Busy, [switch]$InjectFailure, [switch]$Viewer, [switch]$NoRollback, [switch]$InUse) {
    if ($NoRollback -and ($package -ne 'next' -or $Busy -or $Remove -or $InjectFailure -or $Viewer)) {
        throw 'Wrong rollback refusal target'
    }
    if ($Viewer -and ($package -ne 'next' -or $Busy -or $Remove -or $InjectFailure)) { throw 'Wrong viewer target' }
    if ($InjectFailure -and ($package -ne 'next' -or $Busy -or $Remove)) { throw 'Wrong fault target' }
    $fault = if ($InjectFailure) { ' WIXFAILWHENDEFERRED=1' } else { '' }
    # One msiexec invocation only. Never modify machine policy.
    if ($NoRollback) { $fault = ' DISABLEROLLBACK=1' }
    # In the inert run there is no registry marker. If this property
    # survives, LaunchConditions fails before the expected busy action.
    if ($BusyOnly -and $Busy) { $fault += ' SERVICEPRODUCT={67D869C7-8866-4C3E-9FA5-21A001F364B8}' }
    $verb = if ($Remove) { '/x' } else { '/i' }
    $file = Join-Path $packages "$package.msi"
    $log = Join-Path $env:RUNNER_TEMP "$([guid]::NewGuid()).log"
    $p = Start-Process msiexec.exe -ArgumentList "$verb `"$file`" /qn /norestart$fault /l*v! `"$log`"" -PassThru
    if (!$p.WaitForExit(120000)) { throw "MSI timeout: $package $verb" }
    if ($InUse) {
        if (!$Remove) { throw 'Wrong in-use target' }
        # 3010: Windows removed the product and only defers deleting the open image.
        if ($p.ExitCode -notin 0,3010) { throw "Removal with an open window failed: $($p.ExitCode)" }
        Write-Host "$verb $package with an open status window: MSI status $($p.ExitCode)"
        return
    }
    if ($p.ExitCode -ne 0 -or $Busy -or $InjectFailure -or $Viewer -or $NoRollback) {
        Write-Host "$verb $package MSI status $($p.ExitCode); expecting busy=$Busy"
        $details = Read-LabLog $log
        Write-Host (Get-LabDiagnostics $details)
        if ($NoRollback) { Assert-EarlyFailure $p.ExitCode $details LaunchConditions; return }
        if ($Viewer) { Assert-EarlyFailure $p.ExitCode $details CheckServiceIdle; return }
        if ($InjectFailure) { Assert-LateFailure $p.ExitCode $details; return }
        try {
            Assert-Transaction $p.ExitCode $Busy.IsPresent $details
        } catch {
            # Collect other evidence only on the expected exit code, after
            # verifying the original desktop is untouched. Still fail the run.
            if ($Busy -and $p.ExitCode -eq 1603) {
                Write-Warning 'Unproved BlockBusy refusal. This run cannot produce an artifact.'
                return $false
            }
            throw
        }
    }
    if ($Busy) { return $true }
    Write-Host "$verb $package MSI status $($p.ExitCode)"
}

function Healthy($version, [bool]$paired, $prior = 0, $Registration = $version) {
    Assert-Version $Registration
    $PSNativeCommandUseErrorActionPreference = $false
    $name = 'localhost.gourmelyhub.busticco.com'
    for ($i = 0; $i -lt 50; $i++) {
        Start-Sleep -Milliseconds 500
        $raw = curl.exe --silent --fail --max-time 2 --noproxy '*' --resolve "$($name):8181:127.0.0.1" "https://$($name):8181/health"
        if ($LASTEXITCODE) { continue }
        $health = $raw | ConvertFrom-Json
        if ($version -eq $thisVersion) {
            $svc = Service
            if ($svc.State -eq 'Start Pending') { continue }
            $worker = Get-Process -Id (Get-TrialOwner) -ErrorAction Stop
        } else {
            $workers = @(Get-Process print-bridge,engine-a,engine-b -ErrorAction SilentlyContinue)
            if ($workers.Count -ne 1) { throw 'Expected a single legacy process' }
            $worker = $workers[0]
        }
        if ($worker.Id -eq $prior -or $worker.Path -ne $exe -or
            (Get-NetTCPConnection -LocalPort 8181 -State Listen).OwningProcess -ne $worker.Id -or
            $health.version -cne $version -or $health.ok -isnot [bool] -or !$health.ok -or
            $health.relay.paired -isnot [bool] -or $health.relay.paired -ne $paired -or
            $health.local_print_intents.ok -isnot [bool] -or !$health.local_print_intents.ok) {
            throw 'Wrong engine, pairing or ledger'
        }
        if ($paired -and (Get-FileHash $config).Hash -cne $configHash) { throw 'Station settings changed' }
        if ($version -eq $thisVersion) {
            if ($svc.State -ne 'Running' -or $svc.ProcessId -eq $worker.Id -or $worker.SessionId -ne 0 -or
                $svc.PathName -ne ('"' + $exe + '" --service') -or $svc.StartName -ne $account -or
                $svc.StartMode -ne 'Auto' -or $health.configuration_security -or
                (Get-Service GourmelyPrint).ServicesDependedOn) {
                throw 'Unexpected SCM configuration or ACL warning'
            }
            if ($paired) { Wait-PairedHeartbeat $svc.ProcessId $worker }
        } elseif ((Service) -or $worker.Id -ne $legacy.Id -or (Previous) -or (AclSnapshot) -cne $acl) {
            throw 'Legacy process or restored identity mismatch'
        }
        Write-Host "$version healthy; PID $($worker.Id), paired=$paired, ACL warning=$([bool]$health.configuration_security)"
        return $worker
    }
    throw "No trusted local health from $version"
}

Assert-Absent
if ((Test-Path $data) -or (Test-Path $updates) -or (Test-Path $checkpoint) -or (Test-Path (Split-Path $exe))) { throw 'Fresh runner required' }
# The stock desktop checks for a public update on startup. Confine only this image.
New-NetFirewallRule -DisplayName 'Disposable bridge egress guard' -Profile Any `
    -Program $exe -Direction Outbound -Action Block `
    -Protocol TCP -RemotePort 80,443 | Out-Null
if ($BusyOnly) {
    # Separate runner, both actual package templates, inert images only.
    Transaction legacy
    Assert-Version '0.1.9'
    $before = (Get-FileHash $exe).Hash
    $fixture = Start-Process $exe -ArgumentList 'wait-for-interlock' -PassThru
    try {
        if ($fixture.WaitForExit(500)) { throw 'The inert process was not running' }
        $proved = Transaction service -Busy
        Assert-Version '0.1.9'
        if ($fixture.HasExited -or (Service) -or (Previous) -or (Get-FileHash $exe).Hash -cne $before) {
            throw 'Interlock changed the fixture'
        }
        if (!$proved) { throw 'Inert pair: no BlockBusy proof' }
    } finally {
        if (!$fixture.HasExited) { $fixture.Kill() }
        if (!$fixture.WaitForExit(10000)) { throw 'Inert process did not exit' }
    }
    Transaction legacy -Remove
    Assert-Absent
    Write-Host 'Interlock proved with inert executables only. No service or desktop health claim.'
    return
}

# Keep the real upgrade checks ahead of the trial's intentionally held jobs.
# First exercise an empty installation on this VM, then park its private
# directories together. No job is canceled and no queue is removed.
Transaction service
$fresh = Healthy $thisVersion $false
if ((Previous) -or !(Test-Path $config)) { throw 'Invalid clean installation' }
# Kill the engine, then the SCM supervisor. Distinguish in-process
# worker replacement from SCM recovery, and prove the job reaped its child.
$parent = Get-Process -Id (Service).ProcessId -ErrorAction Stop
$fresh.Kill()
if (!$fresh.WaitForExit(10000)) { throw 'Injected crash did not stop process' }
$replacement = Healthy $thisVersion $false $fresh.Id
if ($parent.HasExited -or (Service).ProcessId -ne $parent.Id) { throw 'Worker loss took down supervisor' }
$parent.Kill()
if (!$parent.WaitForExit(10000) -or !$replacement.WaitForExit(10000)) { throw 'Orphan after supervisor loss' }
Healthy $thisVersion $false $replacement.Id | Out-Null
# Three crashes in a day used to leave a shop without printing until a restart.
$failure = (& sc.exe qfailure GourmelyPrint) -join "`n"
if (@([regex]::Matches($failure, 'RESTART')).Count -ne 3) {
    throw 'Windows would not always restart the service'
}
foreach ($crash in 2..5) {
    $dead = Get-Process -Id (Service).ProcessId -ErrorAction Stop
    $engine = Get-TrialOwner
    $dead.Kill()
    if (!$dead.WaitForExit(10000)) { throw 'Supervisor did not stop' }
    Healthy $thisVersion $false $engine | Out-Null
}
Write-Host 'Five supervisor losses in a row: Windows restarted the service every time.'
if ((Service).ProcessId -eq $parent.Id) { throw 'SCM did not replace the supervisor' }
Write-Host 'Engine recovered in place; supervisor loss reaped its child and SCM recovered.'
Invoke-UpgradeProbe $false

$suffix = [guid]::NewGuid()
Rename-Item -LiteralPath $data -NewName "GourmelyPrint-fresh-$suffix"
Rename-Item -LiteralPath $updates -NewName "GourmelyPrint.Updates-fresh-$suffix"


Transaction legacy
Assert-Version '0.1.9'
$oldHash = (Get-FileHash $exe).Hash
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$') { throw 'Missing fixture SID' }
New-Item -ItemType Directory $data | Out-Null
$dirAcl = [Security.AccessControl.DirectorySecurity]::new()
$dirAcl.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;$sid)(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;RC;;;OW)")
Set-Acl -LiteralPath $data -AclObject $dirAcl
@{
    serverUrl = 'http://127.0.0.1:1'; localAuth = 'secret'; label = 'MSI fixture'
    stationToken = [guid]::NewGuid().ToString('N'); localSecret = [guid]::NewGuid().ToString('N')
    defaultPrinter = 'Unattached-MSI-Fixture'; roles = @()
    stationId = [guid]::NewGuid().ToString(); tenantId = [guid]::NewGuid().ToString(); branchId = [guid]::NewGuid().ToString()
} | ConvertTo-Json | Set-Content $config -Encoding utf8NoBOM
$fileAcl = [Security.AccessControl.FileSecurity]::new()
$fileAcl.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;$sid)(A;;FA;;;SY)(A;;FA;;;BA)(A;;RC;;;OW)")
Set-Acl -LiteralPath $config -AclObject $fileAcl
$configHash = (Get-FileHash $config).Hash
$acl = AclSnapshot
$legacy = Start-Process $exe -PassThru
Healthy '0.1.9' $true | Out-Null
try {
    $busyProved = Transaction service -Busy
} finally {
    Healthy '0.1.9' $true | Out-Null
    if ((Get-FileHash $exe).Hash -cne $oldHash) { throw 'Legacy executable changed' }
}
Write-Host "Real paired desktop intact after refusal; BlockBusy proved=$busyProved"
$legacy.Kill()
if (!$legacy.WaitForExit(10000)) { throw 'Legacy did not exit' }
Transaction service
if ((Previous) -cne $sid) { throw 'No exact rollback principal' }
Healthy $thisVersion $true | Out-Null
# The guarded service owns 8181. Send only the synthetic key to the
# loopback address through stdin; no proxy, redirect or command-line token.
$secret = (Get-Content -Raw -LiteralPath $config | ConvertFrom-Json).localSecret
if ($secret -cnotmatch '^[A-Za-z0-9_-]{32,100}$') { throw 'Missing migrated station secret' }
$endpoint = 'localhost.gourmelyhub.busticco.com:8181'
$reply = "Authorization: Bearer $secret" | curl.exe --http1.1 --silent --fail --max-time 25 --noproxy '*' `
    --resolve "${endpoint}:127.0.0.1" --request POST --header '@-' "https://$endpoint/printers/access"
$secret = $null
if ($LASTEXITCODE) { throw 'Access check failed' }
$queue = 'M649-Access-Lab'
$opened = @(($reply | ConvertFrom-Json).printers | Where-Object name -ceq $queue)
if ($opened.Count -ne 1 -or $opened[0].canOpen -isnot [bool] -or !$opened[0].canOpen -or
    $null -ne $opened[0].error -or (Get-PrintJob -PrinterName $queue)) {
    throw 'No positive read-only queue proof'
}
Write-Host 'Service opened the virtual queue; no print jobs.'
# A cashier may be reading the status window when the return begins.
$open = Start-Process $exe -ArgumentList '--status' -PassThru
if ($open.WaitForExit(3000)) { throw 'No status window for the in-use removal' }
$timer = [Diagnostics.Stopwatch]::StartNew()
Transaction service -Remove -InUse
if ((Registered) -or (Service) -or (Previous)) { throw 'In-use removal left the service behind' }
if (!$open.WaitForExit(75000)) { throw 'Status window outlived its product' }
Assert-Absent
if ((AclSnapshot) -cne $acl -or (Get-FileHash $config).Hash -cne $configHash) { throw 'Unsafe return to legacy' }
Transaction legacy
if ((Get-FileHash $exe).Hash -cne $oldHash) { throw 'Legacy image changed' }
$legacy = Start-Process $exe -PassThru
Healthy '0.1.9' $true | Out-Null
Write-Host "MSI removal through healthy 0.1.9: $($timer.ElapsedMilliseconds) ms. Reboot and physical printing NOT tested."
$legacy.Kill()
if (!$legacy.WaitForExit(10000)) { throw 'Restored process did not exit' }
# Rehearse both upgrade outcomes with the original pairing still present.
Transaction service
Healthy $thisVersion $true | Out-Null
Invoke-UpgradeProbe $true
if ((AclSnapshot) -cne $acl -or (Get-FileHash $config).Hash -cne $configHash) { throw 'Next MSI lost legacy ownership' }
Transaction legacy
Assert-Version '0.1.9'
if ((Get-FileHash $exe).Hash -cne $oldHash) { throw 'Legacy image changed before trial' }
# Only this disposable Windows VM rehearses a restrictive client policy.
if ($env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or $env:GITHUB_REF -cnotin @('refs/heads/lab/m649-combined', 'refs/heads/lab/m649-scripts', 'refs/heads/main')) {
    throw 'Disposable trial runner required'
}
function Invoke-LabWindowsShell {
    # Do not inherit an execution policy from the workflow's pwsh process.
    $inherited = $env:PSExecutionPolicyPreference
    try {
        $env:PSExecutionPolicyPreference = $null
        $PSNativeCommandUseErrorActionPreference = $false
        & "$env:SystemRoot/System32/WindowsPowerShell/v1.0/powershell.exe" -NoProfile -NonInteractive @args
        if ($LASTEXITCODE -ne 0) {
            if ('-File' -in $args) { throw "Timed trial rehearsal failed ($LASTEXITCODE)" }
            throw "Trial shell failed ($LASTEXITCODE)"
        }
    } finally {
        $env:PSExecutionPolicyPreference = $inherited
    }
}
function Invoke-RestrictedTrial {
    # Refuse to change any higher-priority scope, including CurrentUser.
    Invoke-LabWindowsShell -Command 'if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -ne 1 -or
        (Get-ExecutionPolicy -Scope MachinePolicy) -ne ''Undefined'' -or
        (Get-ExecutionPolicy -Scope UserPolicy) -ne ''Undefined'' -or
        (Get-ExecutionPolicy -Scope CurrentUser) -ne ''Undefined'' -or
        (Get-ExecutionPolicy -Scope Process) -ne ''Undefined'') { exit 1 }'
    $prior = Invoke-LabWindowsShell -Command 'Get-ExecutionPolicy -Scope LocalMachine'
    if ($prior -isnot [string] -or $prior -cnotin @('Undefined','Restricted','AllSigned','RemoteSigned','Unrestricted','Bypass')) {
        throw 'Unknown Windows policy'
    }
    try {
        Invoke-LabWindowsShell -Command 'Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy Restricted -Force -ErrorAction Stop'
        Invoke-LabWindowsShell -Command 'if ((Get-ExecutionPolicy -Scope LocalMachine) -ne ''Restricted'' -or
            (Get-ExecutionPolicy -Scope Process) -ne ''Undefined'' -or (Get-ExecutionPolicy) -ne ''Restricted'') { exit 1 }'
        Write-Host 'Independent Windows PowerShell 5.1 verified Restricted. Only the lab driver uses RemoteSigned.'
        Invoke-LabWindowsShell -ExecutionPolicy RemoteSigned -File "$PSScriptRoot/trial-lab.ps1"
    } finally {
        Invoke-LabWindowsShell -Command "Set-ExecutionPolicy -Scope LocalMachine -ExecutionPolicy $prior -Force -ErrorAction Stop"
        if ((Invoke-LabWindowsShell -Command 'Get-ExecutionPolicy -Scope LocalMachine') -cne $prior) {
            throw 'Windows policy not restored'
        }
    }
}
Invoke-RestrictedTrial
Assert-Version '0.1.9'
if ((Previous) -or (Service) -or (Get-FileHash $exe).Hash -cne $oldHash -or
    (Get-FileHash $config).Hash -cne $configHash -or (AclSnapshot) -cne $acl) { throw 'Trial restoration drift' }
Transaction legacy -Remove
Assert-Absent

if (!$busyProved) { throw 'Real pair: missing BlockBusy proof despite healthy return' }
$after = (Get-FileHash $serviceMsi -Algorithm SHA256).Hash
Write-Host "MSI SHA256 after return: $after; expected=$tried"
if ($after -cne $tried) { throw 'Tested package changed' }
"$tried  service.msi" | Set-Content -LiteralPath (Join-Path $env:RUNNER_TEMP 'SHA256SUMS') -Encoding ascii
