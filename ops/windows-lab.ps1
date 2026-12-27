# Disposable GitHub-hosted VM only. No operating machine, secrets, or paper.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:LAB_ENVIRONMENT -ne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -ne 'AlexSuarez9521/gourmely-print-bridge' -or
    $env:GITHUB_REF -ne 'refs/heads/lab/cert-only' -or $env:GITHUB_EVENT_NAME -ne 'push' -or
    $env:RUNNER_OS -ne 'Windows' -or !$IsWindows -or $PSVersionTable.PSVersion.Major -lt 7) {
    throw 'Disposable hosted Windows runner required'
}

$report = [ordered]@{
    revision = $env:GITHUB_SHA; stages = @(); outcome = 'failed'
    interactiveAcl = 'pending'; queue = 'not run'; rollback = 'not run'
    networkCut = 'not run: hosted control channel, no independent console or private canary'
}
New-Item -ItemType Directory lab-results | Out-Null
function Record([string]$stage) {
    $report.stages += $stage
    Write-Host $stage
    $report | ConvertTo-Json | Set-Content lab-results/summary.json
}
Record 'Fresh runner preflight'
$data = Join-Path $env:ProgramData 'GourmelyPrint'
$config = Join-Path $data 'config.json'
$exe = Join-Path $env:ProgramFiles 'GourmelyPrint Bridge\print-bridge.exe'
$name = 'localhost.gourmelyhub.busticco.com'
$queue = ''
$script:bridge = $null
$script:expectedAcl = $null
$script:expectedSecurity = $null

function Install-Msi($file, $verb = '/i') {
    $p = Start-Process msiexec.exe -ArgumentList @($verb, ('"' + $file + '"'), '/qn', '/norestart') -PassThru
    if (!$p.WaitForExit(120000) -or $p.ExitCode -ne 0) { throw 'MSI transaction failed or timed out' }
}

function Invoke-Rehearsal($old, $candidate) {
    # FileShare.Read permits Windows Installer to read, but not replace, the package.
    $file = Get-Item -LiteralPath $candidate
    if (!$file.Length -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Invalid candidate MSI'
    }
    $lock = [IO.File]::OpenRead($file.FullName)
    try {
        Install-Msi $old
        Start-Checked '0.1.7'
        Test-Queue '0.1.7'
        $report.oldCertificate = Get-ServedExpiry
        Stop-Bridge
        $report.candidateName = $file.Name
        $report.candidateSizeBytes = $lock.Length
        $report.candidateSha256 = (Get-FileHash -InputStream $lock -Algorithm SHA256).Hash
        Install-Msi $candidate
        try {
            Start-Checked '0.1.9'
            Test-Queue '0.1.9'
            $report.newCertificate = Get-ServedExpiry
            if ($report.newCertificate -cne '2027-03-21') { throw 'Wrong certificate served' }
            Record 'New certificate served and trusted'
        } finally {
            $timer = [Diagnostics.Stopwatch]::StartNew()
            Stop-Bridge
            Install-Msi $candidate '/x'
            if (Test-Path $exe) { throw 'Candidate still present' }
            Install-Msi $old
            Start-Checked '0.1.7'
            $report.rollback = $timer.Elapsed.TotalSeconds
            Record 'Rollback measured in seconds'
            if ($timer.Elapsed.TotalSeconds -ge 300) { throw 'Rollback too slow' }
        }
        if ($script:expectedSecurity) { throw 'Interactive ACL proof unavailable; see summary' }
        # Read back the upload path, not just the original handle or a build digest.
        $tested = Get-Item -LiteralPath $candidate
        if ($tested.Name -cne $report.candidateName -or $tested.Length -ne $report.candidateSizeBytes -or
            (Get-FileHash -LiteralPath $candidate -Algorithm SHA256).Hash -cne $report.candidateSha256) {
            throw 'Rehearsed MSI does not match artifact'
        }
        $report.outcome = 'passed hosted checks only'
    } finally {
        $lock.Dispose()
        Stop-Bridge
        Record 'End of rehearsal'
    }
}

function Stop-Bridge {
    if ($script:bridge -and !$script:bridge.HasExited) {
        $script:bridge.Kill()
        if (!$script:bridge.WaitForExit(10000)) { throw 'Lab process did not exit' }
    }
}

function Check-Health([string]$version) {
    for ($i = 0; $i -lt 30; $i++) {
        if ($script:bridge.HasExited) { throw 'Installed bridge exited' }
        $result = curl.exe --silent --fail --max-time 2 --noproxy '*' --resolve "$($name):8181:127.0.0.1" "https://$($name):8181/health"
        if ($LASTEXITCODE -eq 0) {
            $health = $result | ConvertFrom-Json
            if ($health.ok -isnot [bool] -or !$health.ok -or $health.version -cne $version -or
                $health.relay.paired -isnot [bool] -or !$health.relay.paired -or
                $health.local_print_intents.ok -isnot [bool] -or !$health.local_print_intents.ok) { throw 'Unexpected version, pairing or ledger' }
            $issue = [bool]$health.configuration_security
            if ($null -ne $script:expectedSecurity -and $issue -ne $script:expectedSecurity) {
                throw 'Configuration security changed'
            }
            $script:expectedSecurity = $issue
            if ($issue) { $report.interactiveAcl = 'blocked: security warning; validate with interactive cashier' }
            else { $report.interactiveAcl = 'no health warning' }
            $acl = (Get-Acl $data).Sddl + '|' + (Get-Acl $config).Sddl
            if (($script:expectedAcl -and $script:expectedAcl -ne $acl) -or
                (Get-FileHash $config).Hash -ne $configHash) { throw 'Configuration or ACL changed' }
            $script:expectedAcl = $acl
            Record "Health $version, synthetic pairing and config intact"
            return
        }
        Start-Sleep -Milliseconds 700
    }
    throw 'No trusted HTTPS response from loopback'
}

function Start-Checked([string]$version) {
    if (Get-Process print-bridge -ErrorAction SilentlyContinue) { throw 'Unexpected process' }
    $script:bridge = Start-Process $exe -PassThru
    Check-Health $version
}

# Keep hostname verification on, pin only the transport to loopback.
Add-Type -TypeDefinition @'
using System;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public static class LabSocket {
    public static async Task<string> Send(string name, string secret, string message) {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        using var handler = new SocketsHttpHandler { UseProxy = false };
        handler.ConnectCallback = async (context, ct) => {
            var socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            try {
                await socket.ConnectAsync(IPAddress.Loopback, 8181, ct);
                return new NetworkStream(socket, true);
            } catch { socket.Dispose(); throw; }
        };
        using var invoker = new HttpMessageInvoker(handler);
        using var socket = new ClientWebSocket();
        socket.Options.SetRequestHeader("x-gourmelyprint-token", secret);
        await socket.ConnectAsync(new Uri("wss://" + name + ":8181/print"), invoker, timeout.Token);
        await socket.SendAsync(new ArraySegment<byte>(Encoding.UTF8.GetBytes(message)),
            WebSocketMessageType.Text, true, timeout.Token);
        var reply = new byte[8192];
        var res = await socket.ReceiveAsync(new ArraySegment<byte>(reply), timeout.Token);
        if (!res.EndOfMessage || res.MessageType != WebSocketMessageType.Text)
            throw new Exception("Invalid reply");
        return Encoding.UTF8.GetString(reply, 0, res.Count);
    }
}
'@

function Set-LabQueue([string]$method) {
    $printer = Get-CimInstance Win32_Printer -Filter "Name='$queue'"
    if ($printer.PortName -ne $queue -or $printer.Shared -or
        (Get-PrinterPort -Name $queue).PrinterHostAddress -ne '127.0.0.1') {
        throw 'Not the private loopback queue'
    }
    if ((Invoke-CimMethod -InputObject $printer -MethodName $method).ReturnValue -ne 0) {
        throw 'Virtual queue command failed'
    }
}

function Get-ServedExpiry {
    $tcp = [Net.Sockets.TcpClient]::new('127.0.0.1', 8181)
    $tls = [Net.Security.SslStream]::new($tcp.GetStream())
    try {
        $tls.AuthenticateAsClient($name)
        return ([Security.Cryptography.X509Certificates.X509Certificate2]$tls.RemoteCertificate).NotAfter.ToUniversalTime().ToString('yyyy-MM-dd')
    } finally { $tls.Dispose(); $tcp.Dispose() }
}

# Both versions must answer alike: accepted, same intent, and the constant job 0 that 0.1.7 reports.
function Assert-Accepted($reply, [string]$id, [string]$intent) {
    if ($reply.id -cne $id -or $reply.ok -isnot [bool] -or !$reply.ok -or $reply.jobId -ne 0 -or $reply.printIntentId -cne $intent) {
        throw "Unexpected reply: $($reply | ConvertTo-Json -Compress)"
    }
}

function Test-Queue([string]$version) {
    $script:queue = 'BridgeLab-' + [guid]::NewGuid().ToString('N')
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try {
        $driver = 'Generic / Text Only'
        if (!(Get-PrinterDriver -Name $driver -ErrorAction SilentlyContinue)) {
            Add-PrinterDriver -Name $driver
        }
        Add-PrinterPort -Name $queue -PrinterHostAddress 127.0.0.1 -PortNumber $listener.LocalEndpoint.Port
        Add-Printer -Name $queue -DriverName $driver -PortName $queue
        Set-LabQueue Pause
        Record 'Queue paused'
        $marker = 'ticket-' + [guid]::NewGuid().ToString('N')
        $payload = @{
            op = 'print'; id = 'first'; printIntentId = $marker; printer = $queue
            data = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($marker))
        }
        $request = $payload | ConvertTo-Json -Compress
        $response = [LabSocket]::Send($name, $fixture.localSecret, $request).GetAwaiter().GetResult() | ConvertFrom-Json
        if ($listener.Pending()) {
            throw 'Paused job sent'
        }
        $jobs = @(Get-PrintJob -PrinterName $queue)
        if ($jobs.Count -ne 1 -or $jobs[0].DocumentName -notlike 'GourmelyPrint *') { throw 'Expected one paused job' }
        Assert-Accepted $response 'first' $marker
        Record "$version accepted one waiting document"
        Restart-Service Spooler -ErrorAction Stop
        Check-Health $version
        $after = @(Get-PrintJob -PrinterName $queue)
        if ($after.Count -ne 1 -or $after[0].ID -ne $jobs[0].ID -or
            $after[0].DocumentName -ne $jobs[0].DocumentName) { throw 'Waiting job not preserved' }
        Set-LabQueue Resume
        $accept = $listener.AcceptTcpClientAsync()
        if (!$accept.Wait(30000)) { throw 'No output' }
        $client = $accept.Result
        try {
            $client.ReceiveTimeout = 10000
            $bytes = [IO.MemoryStream]::new()
            $client.GetStream().CopyTo($bytes)
            if ([Text.Encoding]::ASCII.GetString($bytes.ToArray()) -cne $marker) { throw 'Unexpected output' }
        } finally { $client.Dispose() }
        $payload.id = 'replay'
        $replay = [LabSocket]::Send($name, $fixture.localSecret, ($payload | ConvertTo-Json -Compress)).GetAwaiter().GetResult() | ConvertFrom-Json
        Start-Sleep -Seconds 5
        Assert-Accepted $replay 'replay' $marker
        if ($listener.Pending() -or
            @(Get-PrintJob -PrinterName $queue).Count -ne 0) { throw 'Duplicate output or unstable response' }
        Check-Health $version
        $report.queue = 'one RAW payload; no duplicate in observed interval'
        Record "$version one exact output, replay not printed again"
    } finally { $listener.Stop() }
}

if ((Test-Path $data) -or (Test-Path $exe) -or (Get-Process print-bridge -ErrorAction SilentlyContinue) -or
    (Get-NetTCPConnection -LocalPort 8181 -State Listen -ErrorAction SilentlyContinue)) {
    throw 'Not a fresh worker'
}
Start-Service Spooler
foreach ($printer in Get-Printer) {
    if ($printer.Shared -or $printer.Type -ne 'Local' -or
        $printer.DriverName -notmatch '^Microsoft (Print To PDF|XPS Document Writer|Shared Fax Driver)') {
        throw 'Unexpected printer on runner'
    }
    if (Get-PrintJob -PrinterName $printer.Name) { throw 'Pre-existing queue not empty' }
}
$repo = 'AlexSuarez9521/gourmely-print-bridge'
$asset = 'GourmelyPrint-Bridge-setup.msi'
$old = Join-Path $env:RUNNER_TEMP $asset
$release = Invoke-RestMethod "https://api.github.com/repos/$repo/releases/tags/v0.1.7"
$match = @($release.assets | Where-Object name -eq $asset)
if ($match.Count -ne 1 -or $match[0].digest -notmatch '^sha256:[0-9a-f]{64}$') { throw 'Old digest unavailable' }
Invoke-WebRequest "https://github.com/$repo/releases/download/v0.1.7/$asset" -OutFile $old
if ('sha256:' + (Get-FileHash $old -Algorithm SHA256).Hash -ne $match[0].digest) { throw 'Old MSI mismatch' }
$new = @(Get-ChildItem src-tauri/target/release/bundle/msi/*.msi)
if ($new.Count -ne 1) { throw 'Expected one candidate MSI' }
if ($new[0].Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected MSI link' }
$candidate = Join-Path $PWD.Path 'lab-results/GourmelyPrint-Bridge-0.1.9.msi'
Move-Item -LiteralPath $new[0].FullName -Destination $candidate
$report.rollbackSha256 = $match[0].digest.Substring(7)
Record 'MSIs located, published digest matched'

New-Item -ItemType Directory $data | Out-Null
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
icacls.exe $data /inheritance:r /grant:r "*$($sid):(OI)(CI)F" '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Cannot restrict test data' }
$fixture = @{
    serverUrl = 'http://127.0.0.1:1'; localAuth = 'secret'; label = 'Disposable'
    stationToken = [guid]::NewGuid().ToString('N'); localSecret = [guid]::NewGuid().ToString('N')
    stationId = [guid]::NewGuid().ToString(); tenantId = [guid]::NewGuid().ToString()
    branchId = [guid]::NewGuid().ToString(); roles = @()
}
$fixture | ConvertTo-Json | Set-Content $config -Encoding utf8NoBOM
$configHash = (Get-FileHash $config).Hash
Invoke-Rehearsal $old $candidate
