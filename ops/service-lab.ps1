# Disposable, executable-only rehearsal. Not an installer or production updater.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/lab-handover.ps1"
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows

$root = Join-Path $env:ProgramFiles 'GourmelyPrint-Lab'
$legacy = Join-Path $root 'old\print-bridge.exe'
$candidate = Join-Path $root 'new\print-bridge.exe'
$data = Join-Path $env:ProgramData 'GourmelyPrint'
$config = Join-Path $data 'config.json'
$name = 'localhost.gourmelyhub.busticco.com'
$account = 'NT SERVICE\GourmelyPrint'
$queue = 'BridgeLab-' + [guid]::NewGuid().ToString('N')
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$script:session = $null
$script:created = $false
$checkpoint = 'HKLM:\SOFTWARE\GourmelyPrint\Migration'

function Get-PreviousPrincipal {
    if (Test-Path -LiteralPath $checkpoint) { (Get-Item -LiteralPath $checkpoint).GetValue('PreviousPrincipal') }
}

function Assert-Idle {
    if ((Get-Process print-bridge -ErrorAction SilentlyContinue) -or
        (Get-NetTCPConnection -LocalPort 8181 -State Listen -ErrorAction SilentlyContinue)) {
        throw 'Unexpected owner; refusing handover'
    }
}

function Get-ServiceState {
    Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'"
}

function Invoke-Sc {
    & sc.exe @args
    if ($LASTEXITCODE -ne 0) { throw "SCM failed: $args" }
}

function Invoke-Transition($verb) {
    Assert-Idle
    $p = Start-Process $candidate -ArgumentList $verb -PassThru
    if (!$p.WaitForExit(30000) -or $p.ExitCode -ne 0) { throw "$verb failed or timed out" }
}

function Get-Health {
    $PSNativeCommandUseErrorActionPreference = $false # Offline is expected during restart and fault injection.
    $json = curl.exe --silent --fail --max-time 2 --noproxy '*' --resolve "$($name):8181:127.0.0.1" "https://$($name):8181/health"
    if ($LASTEXITCODE -eq 0) { $json | ConvertFrom-Json }
}

function Get-DataAcl {
    (Get-Acl $data).Sddl + '|' + (Get-Acl $config).Sddl
}

function Wait-Healthy($version, $previous = 0) {
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        $health = Get-Health
        if (!$health) { continue }
        $workers = @(Get-Process print-bridge)
        $worker = $workers[0]
        if ($workers.Count -ne 1 -or $worker.Id -eq $previous -or
            (Get-NetTCPConnection -State Listen -LocalPort 8181).OwningProcess -ne $worker.Id) {
            throw 'Unexpected process owns the listener'
        }
        if ($version -eq '0.2.0') {
            $svc = Get-ServiceState
            if ($svc.State -eq 'Start Pending') { continue }
            if ($svc.State -ne 'Running' -or $svc.ProcessId -ne $worker.Id -or $svc.StartName -ne $account -or
                $svc.StartMode -ne 'Auto' -or $worker.Path -ne $candidate -or $worker.SessionId -ne 0) {
                throw 'Not the expected service'
            }
        } elseif ($worker.Id -ne $script:session.Id -or $worker.Path -ne $legacy -or (Get-DataAcl) -cne $acl) {
            throw 'Session or restored ACL mismatch'
        }
        if (($version -eq '0.2.0' -and $health.configuration_security) -or
            $health.ok -isnot [bool] -or !$health.ok -or $health.version -cne $version -or
            $health.relay.paired -isnot [bool] -or !$health.relay.paired -or
            $health.local_print_intents.ok -isnot [bool] -or !$health.local_print_intents.ok -or
            (Get-FileHash $config).Hash -ne $configHash) { throw 'Health, pairing, history or config mismatch' }
        Write-Host "$version healthy, PID $($worker.Id); configuration warning: $([bool]$health.configuration_security)"
        return $worker
    }
    throw "No trusted loopback health from $version"
}

function Start-Legacy {
    Assert-Idle
    $script:session = Start-Process $legacy -PassThru
    Wait-Healthy '0.1.9' | Out-Null
}

function Stop-Worker($worker) {
    $worker.Kill()
    if (!$worker.WaitForExit(10000)) { throw 'Process did not exit' }
}

function Park-Legacy($released) {
    Wait-Healthy '0.1.9' | Out-Null
    if ($listener.Pending() -or @(Get-PrintJob -PrinterName $queue).Count) { throw 'Queue not idle' }
    try { Stop-Worker $script:session }
    finally { $released.Value = $script:session.HasExited }
    Assert-Idle
    if ($listener.Pending() -or @(Get-PrintJob -PrinterName $queue).Count) { throw 'Queue not idle' }
    Move-Item $legacy "$legacy.parked"
}

function Start-Candidate {
    Assert-Idle
    Invoke-Sc create GourmelyPrint binPath= ('"' + $candidate + '" --service') start= auto obj= $account
    $script:created = $true
    Invoke-Sc failure GourmelyPrint reset= 86400 actions= 'restart/3000/restart/5000//0'
    Invoke-Transition service-transfer
    if ((Get-PreviousPrincipal) -cne $sid) { throw 'Wrong rollback principal' }
    Invoke-Sc start GourmelyPrint
}

function Retire-Candidate {
    if ($script:created) {
        Invoke-Sc config GourmelyPrint start= disabled
        if ((Get-ServiceState).State -eq 'Running') { Invoke-Sc stop GourmelyPrint }
        for ($i = 0; $i -lt 30 -and (Get-ServiceState).State -ne 'Stopped'; $i++) {
            Start-Sleep -Milliseconds 500
        }
        if ((Get-ServiceState).State -ne 'Stopped') { throw 'Service did not stop' }
        Assert-Idle
        # A failed transfer may already have changed some ACLs.
        if ($null -ne (Get-PreviousPrincipal)) {
            Invoke-Transition service-restore
            if ($null -ne (Get-PreviousPrincipal)) { throw 'Incomplete ACL restoration' }
        }
        Invoke-Sc delete GourmelyPrint
        for ($i = 0; $i -lt 20 -and (Get-ServiceState); $i++) { Start-Sleep -Milliseconds 500 }
    }
    if ((Get-ServiceState) -or (Get-DataAcl) -cne $acl) { throw 'Unsafe return to session' }
    Assert-Idle
    if ((Get-FileHash $config).Hash -ne $configHash) { throw 'Refusing to reload changed station data' }
    if ($listener.Pending() -or @(Get-PrintJob -PrinterName $queue).Count) { throw 'Unsafe return with pending work' }
    if (Test-Path -LiteralPath "$legacy.parked") {
        if (Test-Path -LiteralPath $legacy) { throw 'Ambiguous legacy executable' }
        Move-Item "$legacy.parked" $legacy
    }
    if ((Get-FileHash $legacy).Hash -ne $legacyHash) { throw 'Unexpected legacy image' }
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

function Send-Ticket($intent, [switch]$Replay) {
    $printer = Get-CimInstance Win32_Printer -Filter "Name='$queue'"
    $port = Get-PrinterPort -Name $queue
    if ($printer.PortName -ne $queue -or $printer.Shared -or $printer.DriverName -ne $driver -or
        $port.PrinterHostAddress -ne '127.0.0.1' -or $port.PortNumber -ne $listener.LocalEndpoint.Port) {
        throw 'Not a private loopback queue'
    }
    $id = [guid]::NewGuid().ToString('N')
    $request = @{
        op = 'print'; id = $id; printIntentId = $intent; printer = $queue
        data = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($intent))
    } | ConvertTo-Json -Compress
    $reply = [LabSocket]::Send($name, $fixture.localSecret, $request).GetAwaiter().GetResult() | ConvertFrom-Json
    if ($reply.id -cne $id -or $reply.ok -isnot [bool] -or !$reply.ok -or
        $reply.jobId -ne 0 -or $reply.printIntentId -cne $intent) { throw 'Wrong WSS reply' }
    if (!$Replay) {
        $accept = $listener.AcceptTcpClientAsync()
        if (!$accept.Wait(30000)) { throw 'No RAW output' }
        $client = $accept.Result
        try {
            $client.ReceiveTimeout = 10000
            $bytes = [IO.MemoryStream]::new()
            $client.GetStream().CopyTo($bytes)
            if ([Text.Encoding]::ASCII.GetString($bytes.ToArray()) -cne $intent) { throw 'Wrong RAW output' }
        } finally { $client.Dispose() }
    }
    Start-Sleep -Seconds 5
    if ($listener.Pending() -or @(Get-PrintJob -PrinterName $queue).Count) { throw 'Extra output or pending job' }
    Write-Host "$intent replay=$Replay; expected RAW count observed (5 s quiet)"
}

Assert-Idle
if ((Test-Path $root) -or (Test-Path $data) -or (Test-Path $checkpoint) -or (Get-ServiceState)) { throw 'Fresh worker required' }
Start-Service Spooler
foreach ($printer in Get-Printer) {
    if ($printer.Shared -or $printer.Type -ne 'Local' -or
        $printer.DriverName -notmatch '^Microsoft (Print To PDF|XPS Document Writer|Shared Fax Driver)' -or
        (Get-PrintJob -PrinterName $printer.Name)) { throw 'Unexpected printer or existing work' }
}
New-Item -ItemType Directory $root, "$root/old", "$root/new", $data | Out-Null
Copy-Item "$env:RUNNER_TEMP/legacy.exe" $legacy
$legacyHash = (Get-FileHash $legacy).Hash
Copy-Item "$env:RUNNER_TEMP/candidate.exe" $candidate
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$') { throw 'Interactive fixture SID unavailable' }
$security = [Security.AccessControl.DirectorySecurity]::new()
$security.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;$sid)(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;RC;;;OW)")
Set-Acl -LiteralPath $data -AclObject $security
$fixture = @{
    serverUrl = 'http://127.0.0.1:1'; localAuth = 'secret'; label = 'Disposable'
    stationToken = [guid]::NewGuid().ToString('N'); localSecret = [guid]::NewGuid().ToString('N')
    defaultPrinter = $queue
    stationId = [guid]::NewGuid().ToString(); tenantId = [guid]::NewGuid().ToString()
    branchId = [guid]::NewGuid().ToString(); roles = @()
}
$fixture | ConvertTo-Json | Set-Content $config -Encoding utf8NoBOM
$fileSecurity = [Security.AccessControl.FileSecurity]::new()
$fileSecurity.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;$sid)(A;;FA;;;SY)(A;;FA;;;BA)(A;;RC;;;OW)")
Set-Acl -LiteralPath $config -AclObject $fileSecurity
$configHash = (Get-FileHash $config).Hash
$acl = Get-DataAcl
$first = 'legacy-' + [guid]::NewGuid().ToString('N')
$second = 'service-' + [guid]::NewGuid().ToString('N')
$listener.Start()
try {
    $driver = 'Generic / Text Only'
    if (!(Get-PrinterDriver -Name $driver -ErrorAction SilentlyContinue)) { Add-PrinterDriver -Name $driver }
    Add-PrinterPort -Name $queue -PrinterHostAddress 127.0.0.1 -PortNumber $listener.LocalEndpoint.Port
    Add-Printer -Name $queue -DriverName $driver -PortName $queue
    Start-Legacy
    Send-Ticket $first
    Invoke-LabHandover -Park ${function:Park-Legacy} -Activate ${function:Start-Candidate} -Exercise {
        $original = Wait-Healthy '0.2.0'
        Send-Ticket $first -Replay
        Send-Ticket $second
        Stop-Worker $original
        Wait-Healthy '0.2.0' $original.Id | Out-Null
        Send-Ticket $second -Replay
    } -Inject {
        $recovered = Wait-Healthy '0.2.0'
        Invoke-Sc config GourmelyPrint start= disabled
        Stop-Worker $recovered
        Write-Host 'Injected candidate failure with SCM restart disabled'
    } -Healthy { return [bool](Get-Health) } -Retire ${function:Retire-Candidate} -Restore {
        Start-Legacy
    }
    Send-Ticket $first -Replay
    Send-Ticket $second -Replay
    Write-Host 'Executable-only hosted rehearsal passed. MSI, reboot, physical printers and production updater NOT proved.'
} finally {
    if ($script:session -and !$script:session.HasExited) { Stop-Worker $script:session }
    $listener.Stop()
}
