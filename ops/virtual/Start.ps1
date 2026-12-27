#Requires -RunAsAdministrator
# Run only in the approved window, using the hash from the independent build log.
param(
    [Parameter(Mandatory=$true)][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$Sha256,
    [Parameter(Mandatory=$true)][ValidateNotNullOrEmpty()][string]$QueueA,
    [Parameter(Mandatory=$true)][ValidateNotNullOrEmpty()][string]$QueueB
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (![Environment]::Is64BitProcess) { throw 'Use x64 PowerShell' }
$homeDir = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GmlyVirtualProbe'
$service = 'GmlyVirtualProbe'
$driver = 'Generic / Text Only'
$source = Join-Path $PSScriptRoot 'Probe.exe'
$exe = Join-Path $homeDir 'Probe.exe'
$id = 'GmlyVirtual' + [guid]::NewGuid().ToString('N')
if ((Get-FileHash -Algorithm SHA256 -LiteralPath $source).Hash -ine $Sha256) { throw 'Hash mismatch' }
if ((Test-Path -LiteralPath $homeDir) -or (Get-Service $service -ErrorAction SilentlyContinue) -or
    (Get-Printer | Where-Object Name -CEQ $id) -or (Get-PrinterPort | Where-Object Name -CEQ $id)) {
    throw 'Occupied probe resources'
}
if (!(Get-PrinterDriver | Where-Object Name -CEQ $driver)) { throw 'Required driver absent; do not install it here' }
if ($QueueA -eq $QueueB -or $QueueA -eq $id -or $QueueB -eq $id -or
    $QueueA -match '[\\/:,\x00-\x1f]' -or $QueueB -match '[\\/:,\x00-\x1f]') { throw 'Two distinct local aliases required' }
function Test-Quiet([long]$Now, [long]$End, [long]$Last) {
    return $Now -lt 45000 -and $End -ge 0 -and $Last -ge 0 -and ($Now - [Math]::Max($Last,$End)) -ge 2000
}
function Assert-Peer($ClientPort,$ServerPort,$ServiceProcess) {
    # Match the client half of the accepted connection while it is still open.
    $rows = @(Get-NetTCPConnection -State Established -LocalAddress '127.0.0.1' -LocalPort $ClientPort `
        -RemoteAddress '127.0.0.1' -RemotePort $ServerPort)
    if ($rows.Count -ne 1 -or $rows[0].OwningProcess -ne $ServiceProcess) {
        throw 'Control peer is not the service'
    }
}
function Assert-Loopback {
    $q = Get-Printer -Name $id
    $p = Get-CimInstance Win32_TCPIPPrinterPort -Filter "Name='$id'"
    if (!$p -or $p.HostAddress -cne '127.0.0.1' -or $p.PortNumber -ne $number -or
        $p.Protocol -ne 1 -or $q.DriverName -cne $driver -or $q.PortName -cne $id -or $q.Shared) {
        throw 'Not a private RAW loopback queue'
    }
}
$control = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$sink = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$peer = $null
$controller = $null
$connections = [Collections.Generic.List[Net.Sockets.TcpClient]]::new()
$phase = 'prepare'
$journal = Join-Path $homeDir 'jobs.txt'
$null = New-Item -ItemType Directory -Path $homeDir
try {
    [IO.File]::WriteAllText((Join-Path $homeDir 'queue.txt'),$id)
    [IO.File]::Copy($source,$exe)
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $exe).Hash -ine $Sha256) { throw 'Staged hash mismatch' }
    $control.ExclusiveAddressUse = $true
    $sink.ExclusiveAddressUse = $true
    $control.Start()
    $sink.Start(32)
    $number = $sink.LocalEndpoint.Port
    Add-PrinterPort -Name $id -PrinterHostAddress '127.0.0.1' -PortNumber $number
    Add-Printer -Name $id -DriverName $driver -PortName $id
    Assert-Loopback
    $account = 'NT AUTHORITY\LocalService'
    # No user credentials; start arguments do not go in the service's image path.
    $cmd = 'create ' + $service + ' binPath= "\"' + $exe + '\"" start= demand obj= "' + $account + '"'
    $sc = Start-Process -FilePath "$env:SystemRoot\System32\sc.exe" -ArgumentList $cmd -Wait -PassThru -NoNewWindow
    if ($sc.ExitCode) { throw 'Cannot register temporary service' }
    $controller = [ServiceProcess.ServiceController]::new($service)
    $phase = 'service-start'
    $controller.Start([string[]]@($id,$control.LocalEndpoint.Port,$QueueA,$QueueB))
    $controller.WaitForStatus('Running',[TimeSpan]::FromSeconds(15))
    $wait = $control.AcceptTcpClientAsync()
    if (!$wait.Wait(12000)) { throw 'No probe' }
    $peer = $wait.Result
    $peer.ReceiveTimeout = 20000
    $stream = $peer.GetStream()
    $reader = [IO.StreamReader]::new($stream,[Text.Encoding]::ASCII)
    $svc = Get-CimInstance Win32_Service -Filter "Name='$service'"
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$($svc.ProcessId)"
    $owner = Invoke-CimMethod -InputObject $proc -MethodName GetOwnerSid
    if ($svc.PathName -cne ('"' + $exe + '"') -or $owner.Sid -ne 'S-1-5-19' -or $proc.SessionId -ne 0 -or
        $reader.ReadLine() -cne "ready $($svc.ProcessId)") { throw 'Wrong identity or session' }
    Assert-Peer $peer.Client.RemoteEndPoint.Port $peer.Client.LocalEndPoint.Port $proc.ProcessId
    Write-Output 'LocalService session 0'
    Assert-Loopback
    $timer = [Diagnostics.Stopwatch]::StartNew()
    # Fresh per-batch label only over the verified connection. Never log it.
    $nonce = [byte[]]::new(16)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($nonce) } finally { $rng.Dispose() }
    $batch = [BitConverter]::ToString($nonce).Replace('-','')
    $phase = 'receive-virtual-batch'
    $stream.Write($nonce,0,$nonce.Length)
    $expected = (1..10 | ForEach-Object { 'PRUEBA - NO PREPARAR ' + $_.ToString('00') + ' ' + $batch + [char]10 }) -join ''
    $data = ''
    $buffer = [byte[]]::new(1024)
    $received = 0
    $finish = -1
    $lastByte = -1
    $settled = $false
    $results = 0
    $line = $reader.ReadLineAsync()
    while ($timer.ElapsedMilliseconds -lt 45000) {
        while ($sink.Pending()) {
            if ($connections.Count -ge 40) { throw 'Unexpected connections' }
            $connections.Add($sink.AcceptTcpClient())
        }
        foreach ($socket in $connections.ToArray()) {
            if (!$socket.Client.Poll(0,[Net.Sockets.SelectMode]::SelectRead)) { continue }
            # A readable socket with no bytes is a FIN. Complete the close
            # now, while the monitor can still finish the virtual job.
            if (!$socket.Available) {
                $socket.Close()
                $null = $connections.Remove($socket)
                continue
            }
            $n = $socket.GetStream().Read($buffer,0,$buffer.Length)
            $lastByte = $timer.ElapsedMilliseconds
            $data += [Text.Encoding]::ASCII.GetString($buffer,0,$n)
            if (!$expected.StartsWith($data,[StringComparison]::Ordinal)) { throw 'Wrong, repeated or reordered output' }
            while ($received -lt ($data -split [char]10).Length - 1) {
                $received++
                Write-Output "received $received elapsed_ms $($timer.ElapsedMilliseconds)"
            }
        }
        while ($line -and $line.IsCompleted) {
            $message = $line.GetAwaiter().GetResult()
            if ($null -eq $message) { throw 'Incomplete service observation' }
            if ($message -ceq 'end') {
                $line = $null
                $finish = $timer.ElapsedMilliseconds
                break
            }
            if ($message -cnotmatch '^(A |B |job |batch_ms |result )[A-Za-z0-9 _,:-]+$') { throw 'Unexpected response' }
            if ($message -cmatch '^job ([1-9]|10) id ([1-9][0-9]*) ') {
                # Persist only the authenticated service's exact id/title pair.
                [IO.File]::AppendAllText($journal, "$($Matches[2]) $batch-$($Matches[1])`n")
            }
            if ($message.StartsWith('result ')) { $results++ }
            Write-Output $message
            $line = $reader.ReadLineAsync()
        }
        if ($data -ceq $expected -and (Test-Quiet $timer.ElapsedMilliseconds $finish $lastByte)) {
            $settled = $true
            break
        }
        Start-Sleep -Milliseconds 5
    }
    $phase = 'verify-output-and-empty-queue'
    Write-Output "batch received=$received observations=$results end_ms=$finish last_ms=$lastByte settled=$settled"
    if (!$settled -or $results -ne 10 -or $finish -lt 0 -or $received -ne 10 -or $data -cne $expected -or
        @(Get-PrintJob -PrinterName $id).Count -ne 0) { throw 'Unconfirmed virtual batch' }
    Write-Output '10/10 loopback; no paper evidence'
} catch {
    $reason = switch ($_.Exception.Message) {
        'Unconfirmed virtual batch' { 'incomplete-or-not-empty' }
        'Wrong, repeated or reordered output' { 'unexpected-bytes' }
        'Incomplete service observation' { 'service-ended-early' }
        'Control peer is not the service' { 'untrusted-peer' }
        default { 'command-error' }
    }
    Write-Warning "probe phase failed: stage=$phase reason=$reason line=$($_.InvocationInfo.ScriptLineNumber) type=$($_.Exception.GetType().Name) code=$($_.Exception.HResult)"
    throw
} finally {
    try {
        if ($controller) { $controller.Dispose() }
        if ($peer) { $peer.Close() }
        foreach ($socket in $connections) { $socket.Close() }
        $control.Stop()
        $sink.Stop()
    } finally {
        try { & "$PSScriptRoot\Undo.ps1" }
        catch {
            Write-Warning "cleanup phase failed: line=$($_.InvocationInfo.ScriptLineNumber) type=$($_.Exception.GetType().Name) code=$($_.Exception.HResult)"
            throw
        }
    }
}
