# Disposable hosted Windows only. Real packages, real installer, invented shop.
# Usage: ops/setup/lab.ps1 -Kit <folder> -Legacy <0.1.9 msi> -Released <0.1.7 msi>
param([Parameter(Mandatory)][string]$Kit, [Parameter(Mandatory)][string]$Legacy, [Parameter(Mandatory)][string]$Released)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/../lab-handover.ps1"
Assert-LabRunner ([Environment]::GetEnvironmentVariables()) $IsWindows

$PSNativeCommandUseErrorActionPreference = $false
$exe = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
$root = 'C:\Program Files\GourmelyPrint Setup'
$data = 'C:\ProgramData\GourmelyPrint'
$config = "$data\config.json"
$shell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$port = 18080
$hub = $null
$pictures = New-Item -ItemType Directory (Join-Path $env:RUNNER_TEMP 'pictures')
if ((Test-Path $root) -or (Test-Path $data) -or (Test-Path $exe)) { throw 'Fresh runner required' }

function Say($text) { Write-Host "[$([datetime]::Now.ToString('HH:mm:ss'))] $text" }
function Check($ok, $text) { if (!$ok) { Show-Log; throw "FAILED: $text" }; Say "ok: $text" }
function Show-Log { if (Test-Path "$root\setup.log") { Get-Content "$root\setup.log" | Write-Host } }
function Kinds { @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' | Where-Object { $_.GetValue('DisplayName') -eq 'GourmelyPrint Bridge' } | ForEach-Object { $_.GetValue('DisplayVersion') }) }
function Service { Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'" }
function Programs { @(Get-CimInstance Win32_Process -Filter "Name='print-bridge.exe'") }
# By command line: a hosted runner can itself live in session zero.
function UserPrograms { @(Programs | Where-Object { $_.CommandLine -notmatch '--(service|engine)\b' }) }
function Phase { if (Test-Path "$root\state.json") { try { (Get-Content -Raw "$root\state.json" | ConvertFrom-Json).Phase } catch { '' } } }
function Tasks { @(Get-ScheduledTask | Where-Object TaskName -like 'GourmelyPrint*' | ForEach-Object TaskName) }
function Msi([string]$Arguments) {
    $p = Start-Process msiexec.exe -ArgumentList "$Arguments /qn /norestart" -PassThru -Wait
    if ($p.ExitCode -notin 0, 3010) { throw "msiexec $Arguments $($p.ExitCode)" }
}
function Start-Hub {
    $script:hub = Start-Process node -ArgumentList "`"$PSScriptRoot/hub.mjs`" $port" -PassThru -WindowStyle Hidden
    foreach ($i in 1..40) { if (Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue) { return }; Start-Sleep -Milliseconds 250 }
    throw 'No stand-in server'
}
function Stop-Hub { if ($hub) { $hub.Kill(); $hub.WaitForExit(); $script:hub = $null } }
# The same command that a remote session uses.
function Start-Setup([string]$Extra = '', [string]$From = $Kit) {
    Start-Process $shell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$From\setup.ps1`" $Extra" -PassThru -NoNewWindow
}
function Invoke-SetupHere([int]$Expected, [string]$Extra = '', [string]$From = $Kit) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Setup $Extra $From
    $null = $p.Handle
    if (!$p.WaitForExit(720000)) { Show-Log; throw 'The installer did not finish' }
    if ($p.ExitCode -ne $Expected) { Show-Log; throw "FAILED: exit $($p.ExitCode), expected $Expected" }
    Say "installer finished with $Expected in $([int]$timer.Elapsed.TotalSeconds) s"
}
function Ask([string]$Line) {
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', 'GourmelyPrint.Connect', 'InOut', 'Asynchronous', 'Identification')
    try {
        $pipe.Connect(10000)
        $bytes = [Text.Encoding]::ASCII.GetBytes("$Line`n")
        $pipe.Write($bytes, 0, $bytes.Length)
        $answer = [IO.StreamReader]::new($pipe).ReadLineAsync()
        if (!$answer.Wait(60000)) { throw 'no answer' }
        $answer.Result | ConvertFrom-Json
    } finally { $pipe.Dispose() }
}
function Reset-Computer([string]$Package) {
    Stop-Hub
    UserPrograms | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    if (Kinds) { Msi "/x `"$Package`"" }
    if ((Kinds) -or (Service) -or (Programs)) { throw 'The computer is not clean' }
    $stamp = [guid]::NewGuid()
    foreach ($path in $data, 'C:\ProgramData\GourmelyPrint.Updates') { if (Test-Path $path) { Rename-Item $path "$(Split-Path $path -Leaf)-$stamp" } }
    Remove-ItemProperty -Path $run -Name 'GourmelyPrint Bridge' -ErrorAction SilentlyContinue
    Get-ScheduledTask | Where-Object TaskName -like 'GourmelyPrint*' | Unregister-ScheduledTask -Confirm:$false
}
# A shop like Pizza Brava: paired, opened by a logon entry and by a task.
function New-Shop([string]$Package) {
    Msi "/i `"$Package`""
    [void](New-Item -ItemType Directory $data)
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;$sid)(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;RC;;;OW)")
    Set-Acl -LiteralPath $data -AclObject $acl
    @{
        serverUrl = "http://127.0.0.1:$port"; localAuth = 'secret'; label = 'Lab till'; roles = @()
        stationToken = [guid]::NewGuid().ToString('N'); localSecret = [guid]::NewGuid().ToString('N')
        stationId = [guid]::NewGuid().ToString(); tenantId = [guid]::NewGuid().ToString(); branchId = [guid]::NewGuid().ToString()
    } | ConvertTo-Json | Set-Content $config -Encoding utf8NoBOM
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;$sid)(A;;FA;;;SY)(A;;FA;;;BA)(A;;RC;;;OW)")
    Set-Acl -LiteralPath $config -AclObject $acl
    Set-ItemProperty -Path $run -Name 'GourmelyPrint Bridge' -Value "`"$exe`""
    $action = New-ScheduledTaskAction -Execute $exe
    [void](Register-ScheduledTask -TaskName 'GourmelyPrint Bridge' -Action $action -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $sid))
    $script:before = @{ exe = (Get-FileHash $exe).Hash; config = (Get-FileHash $config).Hash }
    [void](Start-Process $exe -PassThru)
    foreach ($i in 1..120) { if (Get-NetTCPConnection -State Listen -LocalPort 8181 -ErrorAction SilentlyContinue) { return }; Start-Sleep -Milliseconds 500 }
    throw 'The previous program does not listen'
}
function Assert-New([string]$Name) {
    $service = Service
    $rows = Programs
    Check (@(Kinds).Count -eq 1 -and (Kinds)[0] -like '0.2.*' -and $service.State -eq 'Running' -and $service.StartMode -eq 'Auto') "$Name`: only the new version is registered and it starts with Windows"
    Check ($rows.Count -eq 2 -and !(UserPrograms) -and !($rows | Where-Object SessionId -ne 0)) "$Name`: one supervisor, one engine, nothing in a user session"
    Check (!(Get-ItemProperty $run).PSObject.Properties['GourmelyPrint Bridge'] -and !(Tasks)) "$Name`: no old logon entry, no old task, no installer task"
    Check ((Phase) -eq 'done') "$Name`: finished"
}
function Assert-Old([string]$Name) {
    Check (@(Kinds).Count -eq 1 -and (Kinds)[0] -like '0.1.*' -and !(Service) -and (Get-FileHash $exe).Hash -eq $before.exe) "$Name`: the previous version is back, same file"
    Check ((Get-FileHash $config).Hash -eq $before.config) "$Name`: same station"
    Check ([bool](Get-ItemProperty $run).PSObject.Properties['GourmelyPrint Bridge'] -and (Tasks) -contains 'GourmelyPrint Bridge' -and @(Tasks).Count -eq 1) "$Name`: opens at logon as before"
    if (Select-String -Path "$root\setup.log" -Pattern 'previous-waits-for-sign-in' -Quiet) { Say "$Name`: this machine has no desktop session; opening was left for the next sign-in" }
    else { Check (@(Programs).Count -eq 1 -and @(UserPrograms).Count -eq 1) "$Name`: opened again for the same user" }
}

# Without this the old and the new program would call GitHub and production.
[void](New-NetFirewallRule -DisplayName 'Disposable bridge egress guard' -Profile Any -Program $exe -Direction Outbound -Action Block -Protocol TCP -RemotePort 80,443)

foreach ($word in 'instalando', 'listo', 'regreso', 'sin-cambios') {
    & $shell -NoProfile -ExecutionPolicy Bypass -File "$Kit\aviso.ps1" -Picture "$pictures\aviso-$word.png" -Word $word
    # A machine without a desktop can refuse to draw. Look at the pictures.
    Say "notice $word`: exit $LASTEXITCODE, $((Get-Item "$pictures\aviso-$word.png" -ErrorAction SilentlyContinue).Length) bytes"
}

Say '1. A computer without GourmelyPrint'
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
Reset-Computer "$Kit\service.msi"

Say '2. Over 0.1.9, like Pizza Brava'
New-Shop $Legacy
Start-Hub
Invoke-SetupHere 1
Assert-Old 'refused while the station is not connected'
Stop-Hub
Invoke-SetupHere 0
Assert-New 'over 0.1.9'
Check ((Get-FileHash $config).Hash -eq $before.config -and (Ask '{"op":"status"}').paired) 'over 0.1.9: same station, still paired'
Say '3. Somebody asks for the previous version'
Invoke-SetupHere 0 '-GoBack' $root
Assert-Old 'on request'
Programs | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
[void](Start-Process $exe -PassThru); Start-Sleep -Seconds 20

Say '4. The new program installs but never connects'
$p = Start-Setup
$null = $p.Handle
foreach ($i in 1..600) { if ((Phase) -in 'installing', 'checking') { break }; Start-Sleep -Milliseconds 500 }
Start-Hub
if (!$p.WaitForExit(900000)) { Show-Log; throw 'The return did not finish' }
Check ($p.ExitCode -eq 10) "it goes back by itself ($($p.ExitCode))"
Assert-Old 'by itself'
Stop-Hub
Programs | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
[void](Start-Process $exe -PassThru); Start-Sleep -Seconds 20

Say '5. The installer dies in the middle, nobody is looking'
$p = Start-Setup
foreach ($i in 1..600) { if ((Phase) -eq 'installing') { break }; Start-Sleep -Milliseconds 200 }
Start-Sleep -Seconds 3
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*setup.ps1*' -and $_.CommandLine -notlike '*-Resume*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
Say "killed during '$(Phase)'"
foreach ($i in 1..200) { if ((Phase) -in 'done', 'returned' -and !(Tasks | Where-Object { $_ -eq 'GourmelyPrint Setup' })) { break }; Start-Sleep -Seconds 4 }
if ((Phase) -eq 'done') { Assert-New 'finished by the task' } else { Assert-Old 'finished by the task' }
Reset-Computer $(if ((Phase) -eq 'done') { "$Kit\service.msi" } else { $Legacy })

Say '6. Over the published 0.1.7'
New-Shop $Released
Invoke-SetupHere 0
Assert-New 'over 0.1.7'
Check ((Get-FileHash $config).Hash -eq $before.config -and (Ask '{"op":"status"}').paired) 'over 0.1.7: same station'
Show-Log
Say 'Installer lab passed. No real till, reboot, server or paper. 0.1.8 was never published and is not exercised.'
