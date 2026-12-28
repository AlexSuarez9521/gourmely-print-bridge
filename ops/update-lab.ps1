# Disposable GitHub worker only. Nothing is transferred to a shop or release.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/update-lab-checks.ps1"
Assert-UpdateRunner ([Environment]::GetEnvironmentVariables()) $IsWindows
$PSNativeCommandUseErrorActionPreference = $true
$root = Join-Path $env:ProgramFiles 'GourmelyPrint Bridge'
$bootstrap = Join-Path $root 'print-bridge.exe'
$data = 'C:\ProgramData\GourmelyPrint'
$config = Join-Path $data 'config.json'
$updates = "$data.Updates"
$recordPath = Join-Path $updates 'update.json'
$feed = 'C:\ProgramData\GourmelyPrintLabFeed'
$work = Join-Path $env:RUNNER_TEMP "updater-$([guid]::NewGuid())"
$account = 'NT SERVICE\GourmelyPrint'
$station = [guid]::NewGuid().ToString()
$identity = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$cli = Join-Path $PSScriptRoot '../node_modules/@tauri-apps/cli/tauri.js'

function Service { Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'" }
function Private-Directory($path) {
    New-Item -ItemType Directory $path | Out-Null
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;$identity)(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;RC;;;OW)")
    Set-Acl -LiteralPath $path -AclObject $acl
}
function Signer {
    # Do not forward any CLI output, including from key generation.
    $PSNativeCommandUseErrorActionPreference = $false
    & node $cli signer @args *> $null
    if ($LASTEXITCODE) { throw 'Disposable signer failed' }
}

function Write-LabSignature([ValidateSet('trusted','foreign')]$KeyName, [string]$Path) {
    # One complete option: legacy Windows argument passing drops a standalone
    # empty string and lets the following filename become the password.
    Signer sign -f "$work/$KeyName.key" '--password=' $Path
    if (!(Get-Item -LiteralPath "$Path.sig" -ErrorAction Stop).Length) { throw 'Empty lab signature' }
}

function Build-Engine($version) {
    $env:GOURMELY_LAB_ENGINE_VERSION = $version
    if ($version -eq '0.2.2') { $env:GOURMELY_LAB_FAIL = '1' }
    cargo clean --release --locked -p print-bridge
    cargo build --release --locked --bin print-bridge --features tauri/custom-protocol,service-lab
    Copy-Item "$env:CARGO_TARGET_DIR/release/print-bridge.exe" "$work/$version.exe"
}

function Prepare-Feed([int]$Sequence, $Version, [switch]$WrongManifest, [switch]$WrongImage, [switch]$Excluded, [switch]$Pause) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $offer = @{schema=1; sequence=$Sequence; issued_at=$now; expires_at=($now+3600); stopped=($null -eq $Version)}
    if (!$offer.stopped) {
        $file = "$work/$Version.exe"
        $key = if ($WrongImage) { 'foreign' } else { 'trusted' }
        Write-LabSignature $key $file
        $target = if ($Excluded) { [guid]::NewGuid().ToString() } else { $station }
        $offer += @{
            stations=@($target); minimum_version='0.2.0'; version=$Version; arch='x86_64'
            size=(Get-Item $file).Length; sha256=(Get-FileHash $file).Hash.ToLowerInvariant()
            signature=(Get-Content "$file.sig" -Raw).Trim()
        }
        Copy-Item $file "$feed/service-x86_64.exe" -Force
    }
    # The pause still names an otherwise eligible release. That way
    # station/architecture filtering cannot explain a successful stop.
    if ($Pause) { $offer.stopped = $true }
    $json = "$work/$Sequence.json"
    $offer | ConvertTo-Json -Compress | Set-Content $json -Encoding utf8NoBOM
    $key = if ($WrongManifest) { 'foreign' } else { 'trusted' }
    Write-LabSignature $key $json
    $script:digests[$Sequence] = (Get-FileHash $json).Hash.ToLowerInvariant()
    Publish-LabOffer $Sequence
}

function Publish-LabOffer([int]$Sequence) {
    $json = "$work/$Sequence.json"
    if ((Get-FileHash $json).Hash.ToLowerInvariant() -cne $digests[$Sequence]) { throw 'Changed lab manifest' }
    Copy-Item $json "$feed/service.json" -Force
    Copy-Item "$json.sig" "$feed/service.json.sig" -Force
}

function Read-Record {
    # Never hold up the service's atomic replace, even on a failed check.
    if (!(Test-Path $recordPath)) { return }
    $stream = [IO.File]::Open($recordPath, 'Open', 'Read', [IO.FileShare]'ReadWrite,Delete')
    try {
        $reader = [IO.StreamReader]::new($stream)
        try { $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Get-HealthyEngine($version) {
    $PSNativeCommandUseErrorActionPreference = $false
    $name = 'localhost.gourmelyhub.busticco.com'
    $raw = curl.exe --silent --fail --max-time 2 --noproxy '*' --resolve "$($name):8181:127.0.0.1" "https://$($name):8181/health"
    if ($LASTEXITCODE) { return }
    $health = $raw | ConvertFrom-Json
    if ($health.version -cne $version) { return }
    if ($health.ok -isnot [bool] -or !$health.ok -or $health.configuration_security -or
        $health.relay.paired -isnot [bool] -or !$health.relay.paired -or
        $health.local_print_intents.ok -isnot [bool] -or !$health.local_print_intents.ok -or
        (Get-FileHash $config).Hash -cne $configHash) { throw 'Pairing, ledger or security changed' }
    $svc = Service
    $owners = @(Get-NetTCPConnection -State Listen -LocalPort 8181)
    $workers = @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$supervisor AND (Name='print-bridge.exe' OR Name='engine-a.exe' OR Name='engine-b.exe')")
    $expected = if ($version -eq '0.2.0') { $bootstrap } else { "$updates\engine-a.exe" }
    if ($svc.State -ne 'Running' -or $svc.StartName -ne $account -or $svc.ProcessId -ne $supervisor -or
        $workers.Count -ne 1 -or $owners.Count -ne 1 -or $owners[0].LocalAddress -ne '127.0.0.1' -or
        $workers[0].ExecutablePath -ne $expected -or $workers[0].SessionId -ne 0 -or
        $workers[0].CommandLine -notmatch '\s"?--engine"?$' -or $workers[0].ProcessId -ne $owners[0].OwningProcess) {
        throw 'Wrong supervisor, worker, account or listener'
    }
    return $workers[0].ProcessId
}

# A timeout is still a failure, even when a late sample looks healthy.
# Take independent samples without dumping exceptions or report contents.
function Get-LabProgress($version, $sequence) {
    $manager = $listener = $healthy = $exists = $heartbeat = $floor = 'unknown'
    try {
        $svc = Service
        $manager = $svc.State -eq 'Running' -and $svc.ProcessId -eq $supervisor
    } catch {}
    try {
        $listener = @(Get-NetTCPConnection -State Listen -ErrorAction Stop |
            Where-Object { $_.LocalPort -eq 8181 -and $_.LocalAddress -eq '127.0.0.1' }).Count -eq 1
    } catch {}
    try { $healthy = [bool](Get-HealthyEngine $version) } catch {}
    try {
        $record = Read-Record
        $exists = $null -ne $record
        $heartbeat = $exists -and $record.last_alive -is [long] -and $record.last_alive -gt 0
        $floor = $exists -and $record.feed -is [array] -and $record.feed.Count -eq 2 -and
            $record.feed[0] -is [long] -and $record.feed[0] -eq $sequence -and
            $record.feed[1] -ceq $digests[$sequence]
    } catch {}
    return "supervisor=$manager listener=$listener health=$healthy record=$exists heartbeat=$heartbeat floor=$floor"
}

function Get-LabStages {
    try {
        $events = @(Get-WinEvent -FilterHashtable @{LogName='Application'; Id=(6490..6516); StartTime=$traceStart} -ErrorAction Stop |
            Where-Object ProviderName -CEQ 'GourmelyUpdaterLab' |
            ForEach-Object { Format-LabStage $_ } | Select-Object -Unique)
        if ($events.Count) { return $events -join ',' }
    } catch {}
    return 'unavailable'
}

function Wait-Active($version, $sequence, $blocked, $previous = 0) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt 90) {
        Start-Sleep -Milliseconds 500
        $record = Read-Record
        if (!$record -or !$record.feed -or $record.feed[0] -lt $sequence) { continue }
        if ($blocked -and $record.blocked_through -ne $blocked) { continue }
        if ($version -eq '0.2.1' -and $null -eq $record.active) { continue }
        Assert-UpdateRecord $record $sequence $digests[$sequence] $version $blocked
        $worker = Get-HealthyEngine $version
        if (!$worker -or $worker -eq $previous) { continue }
        Write-Host "Sequence $sequence healthy $version (PID $worker), observed in $($timer.ElapsedMilliseconds) ms"
        return $worker
    }
    Write-Host "Timeout sample: $(Get-LabProgress $version $sequence)"
    Write-Host "Observed lab stages since startup (newest first; 0=no OS code): $(Get-LabStages)"
    throw "Timeout waiting for $version at sequence $sequence"
}

function Assert-Stable($version, $sequence, $blocked, $expected, $seconds, [int]$Rejection=0) {
    if ($Rejection) {
        # Take the cursor after both fixture files have been published. A
        # stopped poller must never satisfy this probe just by doing nothing.
        $cursor = (Get-WinEvent -LogName Application -MaxEvents 1 -ErrorAction Stop).RecordId
        $beat = (Read-Record).last_alive
        if ($cursor -le 0 -or $beat -isnot [long] -or $beat -le 0) { throw 'Missing poll baseline' }
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Seconds 2
        Assert-UpdateRecord (Read-Record) $sequence $digests[$sequence] $version $blocked
        Assert-Engine (Get-HealthyEngine $version) $expected (Service).ProcessId $supervisor
    } while ($timer.Elapsed.TotalSeconds -lt $seconds)
    if ($Rejection) {
        $now = Read-Record
        Assert-UpdateRecord $now $sequence $digests[$sequence] $version $blocked
        if ($now.last_alive -isnot [long] -or $now.last_alive -le $beat) { throw 'Poll heartbeat did not advance' }
        $seen = @(Get-WinEvent -FilterHashtable @{LogName='Application'; Id=$Rejection} -MaxEvents 128 -ErrorAction Stop |
            Where-Object { $_.ProviderName -ceq 'GourmelyUpdaterLab' -and $_.Id -eq $Rejection -and $_.RecordId -gt $cursor })
        if (!$seen.Count) { throw "No new lab rejection event $Rejection" }
        Write-Host "Observed rejection $Rejection after publication and a fresh heartbeat."
    }
    Write-Host "$version stable across $($timer.ElapsedMilliseconds) ms, feed floor $sequence"
}

if ($identity -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$' -or $env:ProgramData -ne 'C:\ProgramData' -or
    (Service) -or (Get-Process print-bridge,engine-a,engine-b -ErrorAction SilentlyContinue) -or
    (Get-NetTCPConnection -LocalPort 8181 -State Listen -ErrorAction SilentlyContinue)) {
    throw 'Expected an idle hosted VM'
}
foreach ($path in $root,$data,$updates,$feed,$work,'HKLM:\SOFTWARE\GourmelyPrint\Migration') {
    if (Test-Path -LiteralPath $path) { throw 'Existing bridge data; refusing rehearsal' }
}
Clear-LabSignerEnvironment
Private-Directory $work
foreach ($name in 'trusted','foreign') { Signer generate --ci '--password=' -w "$work/$name.key" }
$env:GOURMELY_LAB_PUBLIC_KEY = (Get-Content "$work/trusted.key.pub" -Raw).Trim()
if (!$env:GOURMELY_LAB_PUBLIC_KEY -or $env:GOURMELY_LAB_PUBLIC_KEY -ceq (Get-Content "$work/foreign.key.pub" -Raw).Trim()) {
    throw 'Expected independent disposable keys'
}
# Fail before compiling the three engines or registering a service.
$probe = Join-Path $work 'signing probe.json'
'{"stopped":true}' | Set-Content -LiteralPath $probe -Encoding utf8NoBOM
Write-LabSignature 'trusted' $probe
$env:CARGO_TARGET_DIR = Join-Path $work 'target'
Push-Location "$PSScriptRoot/../src-tauri"
try {
    $pinTest = cargo test --release --locked --lib windows_acl::handoff::tests::runtime_pin_allows_publication_but_not_root_replacement -- --exact --nocapture
    $pinTest | Write-Host
    if ($LASTEXITCODE -ne 0 -or !($pinTest -match 'test result: ok. 1 passed; 0 failed;')) {
        throw 'The pinned update directory must support atomic publication without root replacement'
    }
    foreach ($version in '0.2.0','0.2.1','0.2.2') { Build-Engine $version }
} finally { Pop-Location }
if (@(Get-FileHash "$work/*.exe" | Select-Object -ExpandProperty Hash -Unique).Count -ne 3) {
    throw 'Expected three different engine builds'
}

Start-Service Spooler
$queues = @(Get-Printer)
foreach ($queue in $queues) {
    if ($queue.Shared -or $queue.Type -ne 'Local' -or
        $queue.DriverName -notmatch '^Microsoft (Print To PDF|XPS Document Writer|Shared Fax Driver)' -or
        (Get-PrintJob -PrinterName $queue.Name)) { throw 'Unexpected printer or existing work' }
}
if (!$queues.Count) {
    $driver = 'Generic / Text Only'
    if (!(Get-PrinterDriver -Name $driver -ErrorAction SilentlyContinue)) { Add-PrinterDriver -Name $driver }
    $name = "BridgeLab-$([guid]::NewGuid())"
    Add-PrinterPort -Name $name -PrinterHostAddress 127.0.0.1 -PortNumber 1
    Add-Printer -Name $name -DriverName $driver -PortName $name
    $queues = @(Get-Printer -Name $name)
}
New-Item -ItemType Directory $root | Out-Null
Copy-Item "$work/0.2.0.exe" $bootstrap
Private-Directory $data
@{
    serverUrl='http://127.0.0.1:1'; stationId=$station; roles=@(); localAuth='secret'
    stationToken=[guid]::NewGuid().ToString('N'); localSecret=[guid]::NewGuid().ToString('N')
    branchId=[guid]::NewGuid().ToString(); tenantId=[guid]::NewGuid().ToString()
    defaultPrinter=$queues[0].Name; label='Disposable updater'
} | ConvertTo-Json | Set-Content $config -Encoding utf8NoBOM
$acl = [Security.AccessControl.FileSecurity]::new()
$acl.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;$identity)(A;;FA;;;SY)(A;;FA;;;BA)(A;;RC;;;OW)")
Set-Acl -LiteralPath $config -AclObject $acl
$configHash = (Get-FileHash $config).Hash
& sc.exe create GourmelyPrint binPath= ('"' + $bootstrap + '" --service') start= auto obj= $account depend= Spooler
$transfer = Start-Process $bootstrap -WorkingDirectory $root -ArgumentList service-transfer -PassThru
if (!$transfer.WaitForExit(30000) -or $transfer.ExitCode) { throw 'ACL handover failed' }
Private-Directory $feed
& icacls.exe $feed /grant "$($account):(OI)(CI)RX" | Out-Null
$script:digests = @{}
Prepare-Feed 1 $null
$traceStart = Get-Date
Start-Service GourmelyPrint
$supervisor = (Service).ProcessId
$initial = Wait-Active '0.2.0' 1 $null
Assert-Stable '0.2.0' 1 $null $initial 15

Prepare-Feed 2 '0.2.1' -WrongManifest
Assert-Stable '0.2.0' 1 $null $initial 12 -Rejection 6515
Write-Host 'Foreign manifest: feed floor unchanged'
Prepare-Feed 3 '0.2.1' -WrongImage
Assert-Engine (Wait-Active '0.2.0' 3 $null) $initial (Service).ProcessId $supervisor
Assert-Stable '0.2.0' 3 $null $initial 12 -Rejection 6516
Write-Host 'Foreign image: no trial'
Prepare-Feed 4 '0.2.1' -Excluded
Assert-Engine (Wait-Active '0.2.0' 4 $null) $initial (Service).ProcessId $supervisor
Assert-Stable '0.2.0' 4 $null $initial 9
Write-Host 'Another station: no trial'
Prepare-Feed 5 '0.2.1'
$good = Wait-Active '0.2.1' 5 '0.2.1' $initial
Assert-Stable '0.2.1' 5 '0.2.1' $good 15

# Pause a valid next image for this exact station. Wait for its signed
# sequence in durable state, not just an unchanged PID during a timeout.
Prepare-Feed 6 '0.2.2' -Pause
Assert-Engine (Wait-Active '0.2.1' 6 '0.2.1') $good (Service).ProcessId $supervisor
Assert-Stable '0.2.1' 6 '0.2.1' $good 15
Write-Host 'Signed pause persisted for this station; same engine. Resuming at the next sequence.'
$timer = [Diagnostics.Stopwatch]::StartNew()
Prepare-Feed 7 '0.2.2'
do {
    Start-Sleep -Milliseconds 300
    $trial = Get-CimInstance Win32_Process -Filter "ParentProcessId=$supervisor AND Name='engine-b.exe'"
    if ($timer.Elapsed.TotalSeconds -gt 90) { throw 'Failed trial never started' }
} until ($trial)
if ($trial.ExecutablePath -ne "$updates\engine-b.exe" -or $trial.SessionId -ne 0) { throw 'Unexpected trial path or session' }
$restored = Wait-Active '0.2.1' 7 '0.2.2' $good
Write-Host "Unresponsive trial to healthy fallback (including poll): $($timer.ElapsedMilliseconds) ms"
Assert-Stable '0.2.1' 7 '0.2.2' $restored 18
Prepare-Feed 8 '0.2.2'
Assert-Engine (Wait-Active '0.2.1' 8 '0.2.2') $restored (Service).ProcessId $supervisor
Assert-Stable '0.2.1' 8 '0.2.2' $restored 18
# A previously signed, byte-identical release cannot lower either floor.
Publish-LabOffer 7
Assert-Stable '0.2.1' 8 '0.2.2' $restored 15 -Rejection 6514
Write-Host 'Older signed offer refused; same supervisor, engine, sequence and trial floor.'
Stop-Service GourmelyPrint
Write-Host 'Updater lab passed. Simulated clock, file feed and synthetic station; no reboot, live feed or physical printing.'
