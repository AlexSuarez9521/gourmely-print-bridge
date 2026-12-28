$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
function Check($condition) { if (!$condition) { throw "Check at line $($MyInvocation.ScriptLineNumber)" } }
function Reject($code) {
    try { & $code | Out-Null } catch {
        if ($_.Exception.Message -match 'PRIVATE') { throw 'Leaked diagnostic' }
        return
    }
    throw "Unexpected acceptance at line $($MyInvocation.ScriptLineNumber)"
}
# All system boundaries are replaced before sourcing. Never construct a real channel.
$path = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
$svc = [pscustomobject]@{ProcessId=98; State='Running'; StartName='NT SERVICE\GourmelyPrint'; PathName=('"'+$path+'" --service')}
$supervisor = [pscustomobject]@{ProcessId=98; ExecutablePath=$path; SessionId=0; CommandLine=('"'+$path+'" --service')}
$proc = [pscustomobject]@{ProcessId=99; ParentProcessId=98; ExecutablePath=$path; SessionId=0; CommandLine=('"'+$path+'" --engine')}
$duplicate = $false; $otherUser = 0; $swap = $false
$computer = [pscustomobject]@{UserName=$null}
$boot = [datetime]::UtcNow.AddMinutes(-2)
$owner = 99; $peer = 99; $address = '127.0.0.1'; $requests = 0
function Get-CimInstance($ClassName, $Filter, $ErrorAction) {
    switch ($ClassName) {
        Win32_Service { $svc }
        Win32_Process {
            if ($Filter -notmatch 'print-bridge.exe' -or $Filter -notmatch 'engine-a.exe' -or $Filter -notmatch 'engine-b.exe') { throw 'Process set' }
            $supervisor
            $proc
            if ($duplicate) { $proc }
        }
        Win32_ComputerSystem { $computer }
        Win32_OperatingSystem { [pscustomobject]@{LastBootUpTime=$boot} }
        default { throw 'Unexpected CIM class' }
    }
}
function Invoke-CimMethod($InputObject,$MethodName,$ErrorAction) {
    if ($InputObject.ProcessId -eq $otherUser) { return [pscustomobject]@{ReturnValue=0;Domain='NT SERVICE';User='Other'} }
    [pscustomobject]@{ReturnValue=0;Domain='NT SERVICE';User='GourmelyPrint'}
}
function Get-NetTCPConnection($State,$LocalPort,$RemotePort,$ErrorAction) {
    if ($LocalPort -ne 8181) { throw 'Unexpected port' }
    if ($State -eq 'Established' -and $swap) { $proc.ParentProcessId = 42 }
    $who = if ($State -eq 'Listen') { $owner } else { $peer }
    [pscustomobject]@{OwningProcess=$who; LocalAddress=$address; RemoteAddress='127.0.0.1'; RemotePort=49152}
}
. ./ops/trial/channel.ps1
Initialize-TrialChannel
$loggedIn = $false
function Test-TrialSession { $loggedIn }
$health = '{"ok":true,"version":"0.2.0","configuration_security":null,"relay":{"ledger_recovered":null,"connected":true,"paired":true,"label":"PRIVATE"},"local_print_intents":{"ok":true}}'
$queues = '{"printers":[{"name":"CAJA","canOpen":true,"error":null},{"name":"cocina","canOpen":true,"error":null}]}'
$failure = $false
function New-TrialTransport {
    $mock = [pscustomobject]@{Port=49152}
    $mock | Add-Member ScriptMethod Dispose {}
    $mock | Add-Member ScriptMethod Exchange {
        param($route, $number, $trial)
        $script:requests++
        if ($failure) { throw 'PRIVATE' }
        switch ($route) {
            '/health' { [TrialChannel]::ReadHealth($health) }
            '/printers/access' { [TrialChannel]::ReadQueues($queues) }
            '/print' { $script:last = [TrialChannel]::Ticket($number,$trial,'nonce'); $true }
            default { throw 'Unexpected route' }
        }
    }
    $mock
}
$view = Get-TrialHealth
Check ($view.Version -ceq '0.2.0' -and $view.ProcessId -eq 99 -and $view.Connected -and $view.Paired -and $view.HistoryOk)
Check (($view.PSObject.Properties.Name -join ',') -ceq 'Version,Connected,Paired,HistoryOk,ProcessId')
Check (Test-TrialQueues)
Reject { [TrialChannel]::ReadQueues($queues.Replace('true','false')) }
Reject { [TrialChannel]::ReadQueues($queues.Replace('cocina','CAJA')) }
Reject { [TrialChannel]::ReadHealth($health.Replace('true','"true"')) }
Reject { Test-TrialQueues -Origin 'https://invalid.test' }
Reject { Get-TrialHealth -Path '/elsewhere' }
$owner = 42; Reject { Test-TrialQueues }; $owner = 99
$peer = 42; Reject { Test-TrialQueues }; $peer = 99
$address = '0.0.0.0'; Reject { Get-TrialHealth }; $address = '127.0.0.1'
$proc.SessionId = 1; Reject { Get-TrialHealth }; $proc.SessionId = 0
$proc.ExecutablePath = 'wrong'; Reject { Test-TrialQueues }; $proc.ExecutablePath = $path
$proc.ParentProcessId = 42; Reject { Get-TrialHealth }; $proc.ParentProcessId = 98
$supervisor.SessionId = 1; Reject { Get-TrialHealth }; $supervisor.SessionId = 0
$supervisor.ExecutablePath = 'wrong'; Reject { Get-TrialHealth }; $supervisor.ExecutablePath = $path
$owner = 98; Reject { Get-TrialHealth }; $owner = 99
$duplicate = $true; Reject { Get-TrialHealth }; $duplicate = $false
foreach ($entry in $supervisor,$proc) {
    $otherUser = $entry.ProcessId; Reject { Test-TrialQueues }; $otherUser = 0
    $line = $entry.CommandLine
    $entry.CommandLine += ' --extra'; Reject { Test-TrialQueues }; $entry.CommandLine = $line
}
$swap = $true; Reject { Test-TrialQueues }; $swap = $false; $proc.ParentProcessId = 98
Check ($requests -eq 2)
$id = [guid]::NewGuid()
Reject { Send-TrialPaper -Number 3 -TrialId $id }
Reject { Send-TrialPaper -Number 1 -TrialId $id -Printer cocina }
foreach ($n in 1,2) {
    Send-TrialPaper -Number $n -TrialId $id | Out-Null
    $ticket = $last | ConvertFrom-Json
    $text = [Text.Encoding]::ASCII.GetString([Convert]::FromBase64String($ticket.data))
    Check ($ticket.op -ceq 'print' -and $ticket.printer -ceq 'CAJA' -and $text.Contains("PRUEBA - NO PREPARAR $n"))
    Check ($text -ceq ([char]27 + "@PRUEBA - NO PREPARAR $n" + ("`n"*8) + [char]29 + 'V' + [char]1))
    Check ($ticket.printIntentId -ceq "trial-$($id.ToString('N'))-$n")
}
$ack = '{"id":"nonce","ok":true,"jobId":0,"printIntentId":"intent"}'
Check ([TrialChannel]::ReadAck($ack,'nonce','intent'))
# Server-to-client frames on a memory stream. No listener or send call.
function Receive([byte[]]$Frames) {
    $stream=[IO.MemoryStream]::new($Frames)
    $socket=[Net.WebSockets.WebSocket]::CreateFromStream($stream,$false,'test-ack',[TimeSpan]::Zero)
    $timeout=[Threading.CancellationTokenSource]::new(1500)
    try { [TrialChannel]::ReceiveAck($socket,$timeout.Token,'nonce','intent') }
    finally { $socket.Dispose(); $stream.Dispose(); $timeout.Dispose() }
}
$bytes=[Text.Encoding]::UTF8.GetBytes($ack)
Check (Receive (@(129,$bytes.Length) + $bytes))
$first=@(1,4) + $bytes[0..3]
$rest=$bytes[4..($bytes.Length-1)]
Check (Receive ($first + @(128,$rest.Length) + $rest))
Reject { Receive ($first + @(128,1,32)) }
Reject { Receive (@(130,$bytes.Length) + $bytes) }
Reject { Receive ($first + @(136,0)) }
# Valid JSON with trailing padding beyond the aggregate limit.
Reject { Receive (@(1,$bytes.Length) + $bytes + @(128,126,32,0) + (@(32)*8192)) }
foreach ($bad in @($ack.Replace(':0',':1'),$ack.Replace(':0',':"0"'),$ack.Replace('nonce','other'),$ack.Replace('intent','other'))) {
    Reject { [TrialChannel]::ReadAck($bad,'nonce','intent') }
}
$failure = $true
Reject { Send-TrialPaper -Number 1 -TrialId $id }
Check ($requests -eq 5)
$witness = Get-TrialBootWitness
Check ($witness.BootUtc -eq $boot -and $witness.NoInteractiveUser)
$loggedIn = $true; Check (!(Get-TrialBootWitness).NoInteractiveUser)
$loggedIn = $null; Reject { Get-TrialBootWitness }
Write-Host 'Trial channel probes passed'
