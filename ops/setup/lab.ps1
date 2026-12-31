# Disposable hosted Windows only. Real packages, real installer, invented shop.
# Usage: ops/setup/lab.ps1 -Kit <folder> -Legacy <0.1.9 msi> -Released <0.1.7 msi>
param([Parameter(Mandatory)][string]$Kit, [Parameter(Mandatory)][string]$Legacy, [Parameter(Mandatory)][string]$Released, [string]$Only = '')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../lab-handover.ps1"
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows

. "$PSScriptRoot/lab-shop.ps1"
$pictures = New-Item -ItemType Directory (Join-Path $env:RUNNER_TEMP 'pictures')

# Without this the old and the new program would call GitHub and production.
[void](New-NetFirewallRule -DisplayName 'Disposable bridge egress guard' -Profile Any -Program $exe -Direction Outbound -Action Block -Protocol TCP -RemotePort 80,443)

if ($Only -in '', '1') { foreach ($word in 'instalando', 'listo', 'regreso', 'sin-cambios') {
    & $shell -NoProfile -ExecutionPolicy Bypass -File "$Kit\aviso.ps1" -Picture "$pictures\aviso-$word.png" -Word $word
    # A machine without a desktop can refuse to draw. Look at the pictures.
    Say "notice $word`: exit $LASTEXITCODE, $((Get-Item "$pictures\aviso-$word.png" -ErrorAction SilentlyContinue).Length) bytes"
} }

# Every case starts from a clean computer and runs even if another one failed:
# one run has to show everything that is wrong.
$results = [ordered]@{}
$dirty = $false
function Case([string]$Name, [scriptblock]$Body) {
    if ($Only -and !$Name.StartsWith("$Only.")) { return }
    if ($script:dirty) { $results[$Name] = 'NOT RUN: the computer could not be cleaned'; return }
    Say "======== $Name"
    try { . $Body; $results[$Name] = 'ok' }
    catch {
        $results[$Name] = "FAILED: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
        Say $results[$Name]
        try { Show-Log } catch { }
    }
    try { Reset-Computer } catch { $script:dirty = $true; $results["clean after $Name"] = "FAILED: $($_.Exception.Message)" }
}

Case '1. A computer without GourmelyPrint' {
    Invoke-SetupHere 0
    # On a new computer the installer ends by asking for the station's code.
    Say "connection window opened: $(@(UserPrograms).Count)"
    UserPrograms | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Assert-New 'clean'
    $status = Ask '{"op":"status"}'
    Check ($status.ok -and !$status.paired -and $status.version -eq (Get-Content "$Kit\version.txt")) 'the service answers an administrator'
    Invoke-SetupHere 0
    Say 'a second run changes nothing'
    $user = "lab$(Get-Random -Maximum 99999)"
    $secret = ConvertTo-SecureString "Aa1!$([guid]::NewGuid().ToString('N'))" -AsPlainText -Force
    [void](New-LocalUser -Name $user -Password $secret)
    $probe = 'try { $p = New-Object IO.Pipes.NamedPipeClientStream(".","GourmelyPrint.Connect","InOut"); $p.Connect(5000); exit 7 } catch { if ($_.Exception.InnerException -is [UnauthorizedAccessException]) { exit 5 }; exit 6 }'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probe))
    $p = Start-Process $shell -Credential ([pscredential]::new($user, $secret)) -WorkingDirectory 'C:\' -ArgumentList "-NoProfile -EncodedCommand $encoded" -PassThru -Wait
    Check ($p.ExitCode -eq 5) "a normal user is refused by Windows ($($p.ExitCode))"
    # -GoBack while that user is signed out: the logon entry goes into the file of
    # the user's registry.
    $other = (Get-LocalUser $user).SID.Value
    foreach ($i in 1..60) { if (!(Test-Path "Registry::HKEY_USERS\$other")) { break }; Start-Sleep -Seconds 1 }
    Check (!(Test-Path "Registry::HKEY_USERS\$other")) 'the other user is signed out'
    $write = ". '$Kit\machine.ps1'; . '$Kit\flow.ps1'; Set-UserRun '$other' 'GourmelyPrint Bridge' 'C:\x\print-bridge.exe'"
    & $shell -NoProfile -ExecutionPolicy Bypass -Command "$write"
    $profile1 = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$other").ProfileImagePath
    reg.exe load HKU\lab-check "$profile1\NTUSER.DAT" | Out-Null
    $entry = (reg.exe query 'HKU\lab-check\Software\Microsoft\Windows\CurrentVersion\Run' /v 'GourmelyPrint Bridge') -join ' '
    reg.exe unload HKU\lab-check | Out-Null
    Check ($entry -like '*C:\x\print-bridge.exe*') 'a signed-out user gets the logon entry back'
    Remove-LocalUser $user
    Check ((Ask '{"op":"pair","code":"FJTX"}').message -like '*8 letras*') 'an incomplete code is refused here'
    Stop-Service GourmelyPrint
    $value = Get-Content -Raw $config | ConvertFrom-Json
    $value.serverUrl = "http://127.0.0.1:$port"
    [IO.File]::WriteAllText($config, ($value | ConvertTo-Json))
    Start-Service GourmelyPrint
    Start-Hub
    $reply = Ask '{"op":"pair","code":"fjtx 35ah"}'
    Check ($reply.ok -and $reply.paired -and $reply.label -eq 'Caja de prueba' -and ($reply | ConvertTo-Json) -notmatch 'lab-token') 'the code connects the station; the token does not come back'
    Check (!(Ask '{"op":"pair","code":"FJTX-35AH"}').ok) 'the same code does not work twice'
    Restart-Service GourmelyPrint
    Check ((Ask '{"op":"status"}').paired) 'the station survives a restart of the service'
    Check (!(Select-String -Path "$data\*.log" -Pattern 'lab-token|35AH' -Quiet) -and (Test-Path "$data\engine.log") -and (Test-Path "$data\supervisor.log")) 'the logs exist and contain neither the code nor the token'
    # The usual cure for a stuck printer.
    $before1 = (Service).ProcessId
    net.exe stop spooler /y | Out-Host
    Start-Sleep -Seconds 3
    Check ((Service).State -eq 'Running' -and (Service).ProcessId -eq $before1) 'the service survives a stop of the spooler'
    net.exe start spooler | Out-Host
    $seen = 0
    foreach ($i in 1..20) { $seen = (Ask '{"op":"status"}').printers; if ($seen) { break }; Start-Sleep -Seconds 1 }
    Check ($seen -gt 0 -and (Service).ProcessId -eq $before1) "and sees its $seen printers again without a restart"
    try {
        Add-Type -AssemblyName System.Drawing
        Add-Type -Namespace Lab -Name Window -MemberDefinition '[DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags); [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out int4 r); public struct int4 { public int L, T, R, B; }'
        $window = Start-Process $exe -ArgumentList '--connect' -PassThru
        Start-Sleep -Seconds 6
        $window.Refresh()
        $rect = New-Object Lab.Window+int4
        [void][Lab.Window]::GetWindowRect($window.MainWindowHandle, [ref]$rect)
        $image = [Drawing.Bitmap]::new($rect.R - $rect.L, $rect.B - $rect.T)
        $canvas = [Drawing.Graphics]::FromImage($image)
        $dc = $canvas.GetHdc()
        [void][Lab.Window]::PrintWindow($window.MainWindowHandle, $dc, 2)
        $canvas.ReleaseHdc($dc)
        $image.Save("$pictures\conectar.png")
        Say 'connection window drawn'
    } catch { Say "no picture of the connection window: $($_.Exception.Message)" }
    finally { UserPrograms | ForEach-Object { Stop-Process -Id $_.ProcessId -Force } }
}
Case '2. Over 0.1.9, like Pizza Brava' {
    New-Shop $Legacy
    Start-Hub
    Invoke-SetupHere 1
    Assert-Old 'refused while the station is not connected'
    Stop-Hub
    Set-Quiet
    Invoke-SetupHere 0
    Assert-New 'over 0.1.9'
    Check ((Get-FileHash $config).Hash -eq $before.config -and (Ask '{"op":"status"}').paired) 'over 0.1.9: same station, still paired'
    Say 'Somebody asks for the previous version'
    Set-Quiet
    Invoke-SetupHere 0 '-GoBack' $root
    Assert-Old 'on request'
}
Case '4. The new program installs but never connects' {
    New-Shop $Legacy
    $p = Start-Setup
    $null = $p.Handle
    foreach ($i in 1..600) { if ((Phase) -in 'installing', 'checking') { break }; Start-Sleep -Milliseconds 500 }
    Start-Hub
    if (!$p.WaitForExit(900000)) { Show-Log; throw 'The return did not finish' }
    Check ($p.ExitCode -eq 10) "it goes back by itself ($($p.ExitCode))"
    Assert-Old 'by itself'
    Stop-Hub
}
Case '5. The installer dies in the middle, nobody is looking' {
    New-Shop $Legacy
    $p = Start-Setup
    foreach ($i in 1..600) { if ((Phase) -eq 'installing') { break }; Start-Sleep -Milliseconds 200 }
    Start-Sleep -Seconds 3
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*setup.ps1*' -and $_.CommandLine -notlike '*-Resume*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Say "killed during '$(Phase)'"
    foreach ($i in 1..200) { if ((Phase) -in 'done', 'returned' -and !(Tasks | Where-Object { $_ -eq 'GourmelyPrint Setup' })) { break }; Start-Sleep -Seconds 4 }
    if ((Phase) -eq 'done') { Assert-New 'finished by the task' } else { Assert-Old 'finished by the task' }
}
Case '6. Over the published 0.1.7' {
    New-Shop $Released
    Invoke-SetupHere 0
    Assert-New 'over 0.1.7'
    Check ((Get-FileHash $config).Hash -eq $before.config -and (Ask '{"op":"status"}').paired) 'over 0.1.7: same station'
}

$results.GetEnumerator() | ForEach-Object { Say "$($_.Value)  |  $($_.Key)" }
if (!$results.Count) { throw 'No such case' }
if ($results.Values | Where-Object { $_ -ne 'ok' }) { throw 'At least one case failed; the list is above' }
Say 'Installer lab passed. No real till, reboot, server or paper. 0.1.8 was never published and is not exercised.'
