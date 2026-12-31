# Disposable hosted Windows only. The visit itself: the same visita.sh and the
# same helper that will be used in the shop, over a real remote session (SSH) of
# another administrator, without a desktop, while somebody is signed in and 0.1.9
# prints. The package is the approved one, by its hashes. Nothing is built.
param(
    [Parameter(Mandatory)][string]$Candidate, [Parameter(Mandatory)][string]$Legacy,
    [Parameter(Mandatory)][ValidateSet('completa', 'volver', 'corte', 'ultimo')][string]$Road,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{7}$')][string]$Package
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (!$IsWindows -or $env:GITHUB_ACTIONS -cne 'true' -or $env:LAB_ENVIRONMENT -cne 'github-hosted' -or
    $env:GITHUB_REPOSITORY -cne 'AlexSuarez9521/gourmely-print-bridge' -or $env:GITHUB_REF -cne 'refs/heads/lab/m649-visit') {
    throw 'Disposable hosted Windows runner required'
}
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$bash = 'C:\Program Files\Git\bin\bash.exe'
$work = (New-Item -ItemType Directory (Join-Path $env:RUNNER_TEMP 'visita')).FullName
$keep = (New-Item -ItemType Directory -Force (Join-Path $env:RUNNER_TEMP 'evidence')).FullName
$support = 'SoporteLab'
$far = "C:\Users\$support"
$notProved = [Collections.Generic.List[string]]::new()
$times = [Collections.Generic.List[string]]::new()

# ---- the approved bytes -------------------------------------------------------
$kit = (New-Item -ItemType Directory "$work\kit-$Package").FullName
foreach ($line in Get-Content "$PSScriptRoot\candidate-$Package.sha256") {
    $hash, $name = $line -split '  ', 2
    Copy-Item "$Candidate\$name" $kit
    if ((Get-FileHash "$kit\$name").Hash -ne $hash) { throw "Not the approved package: $name" }
}
if ((Get-FileHash $Legacy).Hash -ne 'DFADF0D17B00EA1D4FC48D23E173329DB59E87EF45C656DA5D4F46B4740870D9') { throw 'Not the 0.1.9 of the rehearsal' }
Copy-Item $Legacy "$kit\respaldo-0.1.9.msi"

# ---- the shop -----------------------------------------------------------------
# The server first: 0.1.9 has to be connected, as in the shop.
$server = Start-Process node -ArgumentList "`"$PSScriptRoot\lab-server.mjs`" 18080" -PassThru -WindowStyle Hidden -RedirectStandardOutput "$keep\server.log" -RedirectStandardError "$keep\server.err"
. "$PSScriptRoot/../setup/lab-shop.ps1"
$printer = $null
function Get-Papers { if (Test-Path "$keep\papers.txt") { @(Get-Content "$keep\papers.txt") } else { @() } }
function Start-Printer {
    Remove-Item "$work\printer.stop" -ErrorAction SilentlyContinue
    $script:printer = Start-Process pwsh -ArgumentList "-NoProfile -File `"$PSScriptRoot\lab-printer.ps1`" -Out `"$keep\papers.txt`" -Stop `"$work\printer.stop`"" -PassThru -WindowStyle Hidden
}
function Stop-Printer { Set-Content "$work\printer.stop" 'x'; if ($printer) { [void]$printer.WaitForExit(15000) } }
function Get-Desktop { @(Get-Process explorer -ErrorAction SilentlyContinue) }
# The POS of a shop is a browser over the whole screen. The notice has to be above.
. "$PSScriptRoot/lab-look.ps1"
$camera = $null
function Start-Camera {
    [IO.File]::WriteAllText("$work\pos.html", '<html><title>POS</title><body style="margin:0;background:#1f6feb;overflow:hidden"></body></html>')
    $edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe" | Where-Object { Test-Path $_ })[0]
    [void](Start-Process $edge -ArgumentList "--kiosk `"file:///$("$work/pos.html".Replace('\', '/'))`" --edge-kiosk-type=fullscreen --no-first-run --no-default-browser-check --disable-sync --hide-crash-restore-bubble --user-data-dir=`"$work\edge`"" -PassThru)
    $script:camera = Start-Process pwsh -ArgumentList "-NoProfile -File `"$PSScriptRoot\lab-camera.ps1`" -Folder `"$keep`" -Stop `"$work\camera.stop`"" -PassThru -WindowStyle Hidden
    foreach ($i in 1..60) { if (@(Get-Looks | Select-Object -Last 3 | Where-Object { $_ -like '*|browser' }).Count -eq 3) { break }; Start-Sleep -Milliseconds 500 }
    Check (@(Get-Looks | Select-Object -Last 3 | Where-Object { $_ -like '*|browser' }).Count -eq 3) "a browser covers the whole screen [$(Get-Looks | Select-Object -Last 1)]"
    # A check that cannot go red proves nothing: with only the browser, it must.
    $red = @(Get-NoticeFaults (Get-Looks) ([datetime]::Now.AddSeconds(-1)) ([datetime]::Now))
    Check ($red.Count -ge 2) "without the notice this check is red: $($red -join '; ')"
}
function Get-Looks { if (Test-Path "$keep\screen.txt") { @(Get-Content "$keep\screen.txt") } else { @() } }
function Stop-Camera { Set-Content "$work\camera.stop" 'x'; if ($camera) { [void]$camera.WaitForExit(15000) }; Get-Process msedge -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }
# By the installer's own record: its first change and its end.
function Test-Notice([string]$First, [string]$Last, [string]$Name) {
    $lines = @(Get-Content "$root\setup.log" -Encoding utf8)
    $at = foreach ($word in $First, $Last) { [datetime]::ParseExact(@($lines | Where-Object { $_ -like "* $word" })[-1].Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null) }
    $faults = @(Get-NoticeFaults (Get-Looks) $at[0] $at[1])
    $said = ''; foreach ($row in Get-Looks) { $when, $what = $row -split '\|'; if ($what -ne $said) { Write-Host "    screen $when $what"; $said = $what } }
    Check (!$faults.Count) "$Name`: the notice was on the screen, above the browser, from before '$First' ($($at[0].ToString('HH:mm:ss'))) until after '$Last' ($($at[1].ToString('HH:mm:ss'))) $($faults -join '; ')"
}
function Set-Shop {
    # Otherwise the programs would call GitHub and production.
    [void](New-NetFirewallRule -DisplayName 'Disposable bridge egress guard' -Profile Any -Program $exe -Direction Outbound -Action Block -Protocol TCP -RemotePort 80,443)
    foreach ($name in 'cocina', 'tirilla 58') { Add-Printer -Name $name -DriverName 'Generic / Text Only' -PortName 'Lab-Closed' }
    New-Shop $Legacy
    Check (@(Get-Desktop).Count -eq 1 -and $env:USERNAME -ne $support) "$env:USERNAME is signed in, with one desktop, in session $(@(Get-Desktop)[0].SessionId)"
}
# Hosted machines come with the antivirus turned off and the whole disk excluded.
# Updating its signatures restarts it: on 31 Dec one question in that second
# answered «Provider load failure», the lab gave up there and called it off.
function Get-Guard {
    try {
        $now = Get-MpComputerStatus -ErrorAction Stop
        [pscustomobject]@{ On = $now.RealTimeProtectionEnabled -and $now.AMRunningMode -eq 'Normal' -and $now.AntivirusSignatureAge -le 7
            Text = "mode=$($now.AMRunningMode) real time=$($now.RealTimeProtectionEnabled) signatures=$($now.AntivirusSignatureAge) days" }
    } catch { [pscustomobject]@{ On = $false; Text = $_.Exception.Message.Trim() } }
}
function Invoke-Guard([string]$Name, [scriptblock]$Do) {
    foreach ($turn in 1..8) { try { [void](& $Do); return } catch { Say "antivirus, $Name, turn $turn`: $($_.Exception.Message.Trim())"; Start-Sleep -Seconds 5 } }
}
function Set-Antivirus {
    Remove-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Advanced Threat Protection' -Name ForceDefenderPassiveMode -ErrorAction SilentlyContinue
    # GitHub's own programs stay out of its reach: losing them loses the machine.
    $theirs = @(Get-Process | Where-Object { $_.ProcessName -match '^Runner\.|hosted-compute|provisioner' -and $_.Path } | ForEach-Object { Split-Path $_.Path } | Sort-Object -Unique)
    Say "left alone: $($theirs -join ', ')"
    if ($theirs.Count) { Invoke-Guard 'runner' { Add-MpPreference -ExclusionPath $theirs -ErrorAction Stop } }
    $turnOn = { Set-MpPreference -DisableRealtimeMonitoring $false -DisableBehaviorMonitoring $false -DisableIOAVProtection $false -DisableScriptScanning $false -DisableArchiveScanning $false -DisableBlockAtFirstSeen $false -ErrorAction Stop }
    Invoke-Guard 'settings' $turnOn
    Invoke-Guard 'exclusions' {
        $now = Get-MpPreference -ErrorAction Stop
        foreach ($kind in 'ExclusionPath', 'ExclusionProcess', 'ExclusionExtension') {
            $list = @($now.$kind | Where-Object { $_ -and $_ -notin $theirs }); if ($list.Count) { $ask = @{ $kind = $list }; Remove-MpPreference @ask -ErrorAction Stop }
        }
    }
    try { Update-MpSignature -ErrorAction Stop } catch { Say "signatures: $($_.Exception.Message.Trim())" }
    # On, and still on fifteen seconds later.
    $until = [datetime]::Now.AddMinutes(4); $good = 0; $said = ''; $turn = 0
    while ([datetime]::Now -lt $until) {
        $guard = Get-Guard; $turn++
        if ($guard.Text -ne $said) { $said = $guard.Text; Say "antivirus: $said" }
        if ($guard.On) { $good++ } else { $good = 0 }
        if ($good -ge 4) { return $true }
        if (!$guard.On -and $turn % 6 -eq 0) { try { Start-Service WinDefend -ErrorAction Stop; [void](& $turnOn) } catch { Say "antivirus, again: $($_.Exception.Message.Trim())" } }
        Start-Sleep -Seconds 5
    }
    $false
}

# ---- the remote session ---------------------------------------------------------
function Invoke-Bash([string]$Command) { & $bash --login -c $Command }
function Set-Remote {
    $secret = ConvertTo-SecureString "Aa1!$([guid]::NewGuid().ToString('N'))" -AsPlainText -Force
    [void](New-LocalUser -Name $support -Password $secret)
    Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $support
    if (!(Get-Service sshd -ErrorAction SilentlyContinue)) { Say 'adding the SSH server of Windows'; [void](Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0') }
    Set-Service sshd -StartupType Manual
    Start-Service sshd
    $mine = "$env:USERPROFILE\.ssh"
    [void](New-Item -ItemType Directory -Force $mine)
    Remove-Item "$mine\visita*" -ErrorAction SilentlyContinue
    Invoke-Bash "ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/visita" | Out-Host
    [IO.File]::WriteAllText("$mine\config", "Host tienda`n  HostName 127.0.0.1`n  User $support`n  IdentityFile ~/.ssh/visita`n  IdentitiesOnly yes`n  StrictHostKeyChecking no`n  UserKnownHostsFile /dev/null`n  LogLevel ERROR`n")
    Invoke-Bash 'chmod 700 ~/.ssh; chmod 600 ~/.ssh/visita ~/.ssh/config'
    $keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
    Copy-Item "$mine\visita.pub" $keys -Force
    icacls.exe $keys /setowner '*S-1-5-32-544' | Out-Host
    icacls.exe $keys /inheritance:r /grant '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Host
    foreach ($i in 1..10) { $who = [string](Invoke-Bash 'ssh -o BatchMode=yes tienda whoami' | Select-Object -Last 1); if ($who) { break }; Start-Sleep -Seconds 3 }
    Check ($who -like "*\$support") "remote session of $who"
    $facts = "`"p `$((Get-Process -Id `$PID).SessionId) `$(([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]544)) `$(`$PSVersionTable.PSVersion.Major)`""
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($facts))
    $facts = [string](Invoke-Bash "ssh -o BatchMode=yes tienda 'powershell -NoProfile -EncodedCommand $encoded' </dev/null" | Where-Object { $_ -like 'p *' })
    Check ($facts -eq 'p 0 True 5') "it has no desktop (session 0), is an administrator and runs PowerShell 5 [$facts]"
    Check ((Test-Path $far) -and @(Get-Desktop).Count -eq 1) 'its folder exists, and it opened no desktop'
}
# Cut the way the shop's internet does: everything that is open dies.
function Stop-Remote { Stop-Service sshd -Force; Get-Process 'sshd*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue }

# ---- what our trials left, and what is somebody else's ----------------------------
$ours = 'C:\Program Files\GourmelyPrint Trial', 'C:\Program Files\GourmelyPrint Trial 2026-12-27', 'C:\Program Files\GourmelyPrint Trial 2026-12-30 2250', "$far\lab018\kit-816"
$theirs = 'C:\Program Files\GourmelyPrint Otro\no-tocar.txt', "$far\lab018\pantalla.ps1", 'C:\Users\Public\Desktop\Otro.lnk'
function Set-Leftovers {
    foreach ($folder in $ours) {
        [void](New-Item -ItemType Directory "$folder\interno")
        Set-Content "$folder\plan.json" '{}'; Set-Content "$folder\interno\historia.bin" 'x'
        Set-ItemProperty "$folder\plan.json" -Name IsReadOnly -Value $true
        icacls.exe $folder /inheritance:r /grant '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' | Out-Null
    }
    [void](New-Item -ItemType Directory 'C:\Program Files\GourmelyPrint Otro')
    Set-Content $theirs[0] 'x'; Set-Content $theirs[1] 'x'; Set-Content 'C:\Users\Public\pantalla.ps1' 'x'
    $links = New-Object -ComObject WScript.Shell
    foreach ($pair in @('Prueba.lnk', "$($ours[0])\print-bridge.exe"), @('Otro.lnk', 'C:\Windows\notepad.exe')) {
        $link = $links.CreateShortcut("C:\Users\Public\Desktop\$($pair[0])"); $link.TargetPath = $pair[1]; $link.Save()
    }
    [void](Register-ScheduledTask -TaskName 'AvisoPantalla' -Action (New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c exit'))
}

# ---- the folder of the visit, with the file of this shop -----------------------------
function Set-Visit {
    Copy-Item "$PSScriptRoot\visita.sh", "$PSScriptRoot\pb.sh" $work
    Copy-Item "$PSScriptRoot\remoto" $work -Recurse
    [IO.File]::WriteAllText("$work\kit-$Package.sha256", ((Get-ChildItem $kit -File | ForEach-Object { "$((Get-FileHash $_.FullName).Hash.ToLowerInvariant())  $($_.Name)" }) -join "`n") + "`n")
    [IO.File]::WriteAllText("$work\tienda.env", "EQUIPO=tienda`nUSUARIO=$env:USERNAME`nRV='$far\visita'`nVIEJO=$((Get-FileHash $exe).Hash)`nPAQUETE=$Package`n")
    [IO.File]::WriteAllText("$work\servidor.sql", "estado`n"); [IO.File]::WriteAllText("$work\servidor-manana.sql", "estado`n")
    [void](New-Item -ItemType Directory "$work\tools")
    [IO.File]::WriteAllText("$work\tools\o.sh", "curl -s -m 10 http://127.0.0.1:18080/lab/estado`n")
    $env:VISITA_TOOLS = "$work\tools".Replace('\', '/')
    $env:VISITA_REGISTRO = "$keep\registro".Replace('\', '/')
}
$cd = "cd '$($work.Replace('\', '/'))' && timeout -k 10 600 bash ./visita.sh"
$said = ''
function Step([string]$What, [int]$Expected = 0) {
    Say "================ visita.sh $What"
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $lines = @(Invoke-Bash "$cd $What" | ForEach-Object { Write-Host "  $_"; $_ })
    $code = $LASTEXITCODE
    $script:said = $lines -join "`n"
    $times.Add("$What`: code $code, $([int]$timer.Elapsed.TotalSeconds) s")
    Check ($code -eq $Expected) "visita.sh $What ends with $code"
}
function Test-Said([string]$Pattern, [string]$Name) { Check ($said -match $Pattern) $Name }
# What a hosted machine cannot be is written down, and never passes in silence.
function Step-Look {
    try { Step 'mirar' } catch {
        $bad = @($said -split "`n" | Where-Object { $_ -match '^\s*MAL ' })
        $other = @($bad | Where-Object { $_ -notmatch 'antivirus de Windows|protección encendida|días de las firmas|Windows pide reiniciar' })
        if (!$bad.Count -or $other.Count) { throw }
        foreach ($line in $bad) { if ($line -match 'pide reiniciar') { Say "of this machine: $line" } else { $notProved.Add("mirar: $($line.Trim())") } }
        [IO.File]::WriteAllText("$keep\registro\ok-mirar", '')
    }
}
function Test-Papers([int]$Count, [string]$Name) {
    foreach ($i in 1..20) { if (@(Get-Papers).Count -ge $Count) { break }; Start-Sleep -Milliseconds 500 }
    Start-Sleep -Seconds 2
    $papers = @(Get-Papers); $papers | ForEach-Object { Write-Host "    paper $_" }
    Check ($papers.Count -eq $Count -and !@($papers | Where-Object { $_ -notlike '*|CAJA|*' }).Count) "$Name`: $($papers.Count) papers, only in CAJA"
    Check (!@($papers | Where-Object { $_ -like '*|False|*' }).Count) "$Name`: NO PREPARAR on every paper that could be read ($(@($papers | Where-Object { $_ -like '*|True|*' }).Count))"
}

# This side dies. Only what this rehearsal started: the programs of Git for
# Windows that are younger than the step.
function Stop-Near($Timer) {
    $since = [datetime]::Now - $Timer.Elapsed
    Get-CimInstance Win32_Process | Where-Object { $_.Name -in 'bash.exe', 'ssh.exe', 'tee.exe', 'timeout.exe' -and $_.ExecutablePath -like 'C:\Program Files\Git\*' -and $_.CreationDate -ge $since.AddSeconds(-1) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

# ---- the till freezes in the middle of the way back, and somebody restarts it --------
function Invoke-Freeze {
    Say '================ visita.sh volver (everything will die in the middle)'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    [void](Start-Process $bash -ArgumentList "--login -c `"$cd volver > '$("$keep\volver-1.txt".Replace('\', '/'))' 2>&1`"" -PassThru -WindowStyle Hidden)
    while ($timer.Elapsed.TotalSeconds -lt 240 -and (Phase) -notin 'returning', 'returned') { Start-Sleep -Milliseconds 100 }
    $during = Phase
    Start-Sleep -Milliseconds 700
    Get-ScheduledTask -TaskName 'GourmelyPrint Setup' -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null
    Get-CimInstance Win32_Process | Where-Object { $_.Name -in 'msiexec.exe', 'print-bridge.exe' -or ($_.Name -eq 'powershell.exe' -and $_.CommandLine -match 'setup\.ps1|aviso\.ps1|visita\.ps1') } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Stop-Near $timer
    Say "everything died during '$during' after $([int]$timer.Elapsed.TotalSeconds) s: registered [$(@(Kinds) -join ', ')], service [$([bool](Service))], file [$([IO.File]::Exists($exe))]"
    Check ($during -eq 'returning') 'it died in the middle of the way back'
    # The worst for the notice: nobody left to take it away, and no orders to read.
    # It covers the till, so it has to leave by itself.
    Remove-Item 'C:\Program Files\GourmelyPrint Visita\estado.txt' -Force
    $alone = [Diagnostics.Stopwatch]::StartNew()
    $signs = { @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*GourmelyPrint Visita\cartel.ps1*' }).Count }
    while ($alone.Elapsed.TotalSeconds -lt 60 -and (& $signs)) { Start-Sleep -Milliseconds 500 }
    Check (!(& $signs)) "the notice left the till by itself after $([int]$alone.Elapsed.TotalSeconds) s"
    # What Windows does when it starts and that person signs in.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    if (Service) { try { Start-Service GourmelyPrint -ErrorAction Stop } catch { Say "the service did not start: $($_.Exception.Message)" } }
    if ((Test-RunEntry) -and [IO.File]::Exists($exe)) { [void](Start-Process $exe -PassThru) }
    if (Get-ScheduledTask -TaskName 'GourmelyPrint Setup' -ErrorAction SilentlyContinue) { Enable-ScheduledTask -TaskName 'GourmelyPrint Setup' | Out-Null; Start-ScheduledTask -TaskName 'GourmelyPrint Setup' }
    $who = ''
    while ($clock.Elapsed.TotalSeconds -lt 240) { $who = Get-Who; if ($who) { break }; Start-Sleep -Milliseconds 700 }
    Say "somebody prints after $([int]$clock.Elapsed.TotalSeconds) s: '$who'"
    while ($clock.Elapsed.TotalSeconds -lt 300 -and ((Phase) -ne 'returned' -or (Get-ScheduledTask -TaskName 'GourmelyPrint Setup' -ErrorAction SilentlyContinue))) { Start-Sleep -Seconds 1 }
    Say "ended by itself after $([int]$clock.Elapsed.TotalSeconds) s: phase '$(Phase)', prints '$(Get-Who)'"
    Check ((Phase) -eq 'returned' -and (Get-Who) -eq 'old') 'the restart leaves 0.1.9 printing, without anybody asking'
}

# ---- instalar, with everything that went wrong before ----------------------------------
function Install-WithCuts {
    $first = "$keep\instalar-1.txt"
    Say '================ visita.sh instalar (the connection will be cut, and then this side dies)'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $near = Start-Process $bash -ArgumentList "--login -c `"$cd instalar > '$($first.Replace('\', '/'))' 2>&1`"" -PassThru -WindowStyle Hidden
    $notice = $null
    while ($timer.Elapsed.TotalSeconds -lt 420) {
        if (!$notice) {
            $notice = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*GourmelyPrint Visita\cartel.ps1*' } | Select-Object -First 1
            if ($notice) {
                $owner = (Invoke-CimMethod -InputObject $notice -MethodName GetOwner).User
                Say "the notice is open: user $owner, session $($notice.SessionId)"
                Check ($owner -eq $env:USERNAME -and $notice.SessionId -eq @(Get-Desktop)[0].SessionId) 'the notice is on the desktop of the person who is signed in'
            }
        }
        if ((Phase) -in 'installing', 'checking', 'done', 'returned') { break }
        if ($near.HasExited) { break }
        Start-Sleep -Milliseconds 300
    }
    Say "phase '$(Phase)' after $([int]$timer.Elapsed.TotalSeconds) s: cutting the connection"
    $during = Phase
    Stop-Remote
    Start-Sleep -Seconds 9
    $task = @(Get-ScheduledTask | Where-Object TaskName -like 'VisitaAlex-instalar*' | ForEach-Object { "$($_.State) as $($_.Principal.UserId)" }) -join ', '
    Say "without connection: task [$task], phase '$(Phase)'"
    Check ($task -like 'Running*' -or (Phase) -eq 'done') 'the work goes on without the connection'
    Start-Service sshd
    foreach ($i in 1..40) { if ($near.HasExited -or (Select-String -Path $first -Pattern 'volvi. la conexi|VOLVI|SEGUIR' -Quiet)) { break }; Start-Sleep -Milliseconds 500 }
    Stop-Near $timer
    Get-Content $first -Encoding utf8 | ForEach-Object { Write-Host "  $_" }
    Check ([bool](Select-String -Path $first -Pattern 'digo 255' -Quiet)) 'this side saw that the connection was lost, and did not stop'
    Check ($during -in 'installing', 'checking') "the cut was in the middle [$during]"
    Check ([bool]$notice) 'the notice was seen'
    Step 'instalar'
    Test-Said 'ya estaba en marcha|ya había terminado' 'asked again, it only looks'
}

# ---------------------------------------------------------------------------------------
if (!(Set-Antivirus)) { Say 'THIS MACHINE CANNOT BE USED: its antivirus does not turn on'; if (!$server.HasExited) { $server.Kill() }; exit 3 }
$closed = $null
try {
    Set-Shop
    Set-Remote
    Set-Leftovers
    Set-Visit
    foreach ($key in 'Component Based Servicing\RebootPending', 'WindowsUpdate\Auto Update\RebootRequired') {
        Remove-Item "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\$key" -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Without this the desktop opens by itself when it is closed below.
    Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -Name AutoRestartShell -Value 0
    Start-Printer
    Step-Look
    Check (!$notProved.Count) 'the antivirus of Windows is on'
    Start-Camera
    Step 'copiar'
    Step 'antivirus'
    Test-Said 'PREVIO=bien legacy 0\.1\.9' 'as SYSTEM, the installer says that it can'
    if ($Road -eq 'ultimo') {
        # Between copying and installing, one file there stops being the approved one.
        Add-Content "$far\visita\kit\flow.ps1" '# otra cosa'
        Step 'instalar' 1
        Test-Said 'no están los archivos aprobados: flow\.ps1' 'it refuses, and says which file'
        Check (!(Test-Path $root)) 'the installer did not start'
        Step 'copiar'
        Step 'antivirus'
    }
    if ($Road -eq 'completa') { Install-WithCuts } else { Step 'instalar' }
    Test-Said 'SALIDA DEL INSTALADOR: 0' 'the exit code is shown'
    Check (@(Select-String -Path "$root\setup.log" -Pattern ' prepared$').Count -eq 1) 'installed once'
    Check (!(Select-String -Path "$root\setup.log" -Pattern 'healthy-without-internet' -Quiet)) 'accepted because the station connected'
    Test-Said 'el aviso se vio de' 'the step says from when to when the notice was seen'
    Test-Notice 'prepared' 'done' 'installing'
    Step 'comprobar'

    if ($Road -eq 'completa') {
        Step 'papel-caja'
        Step 'papel-caja'
        Test-Papers 1 'the step asked twice'
        Step 'papel-caja si'
        $ticket = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("PRUEBA`nNO PREPARAR`nDEL SERVIDOR`n`n`n"))
        $answer = Invoke-RestMethod 'http://127.0.0.1:18080/lab/papel' -Method Post -Body $ticket -ContentType 'text/plain' | ConvertTo-Json -Compress
        Check ($answer -like '*"ok":true*') "a paper sent by the server [$answer]"
        Test-Papers 2 'one from the server'
        # A hosted machine cannot be switched off. Everything that can stop, stops:
        # the desktop, the service, the spooler and the remote access.
        $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.AddMinutes(-1)
        [IO.File]::WriteAllText("$keep\registro\apagado-desde", $boot.ToString('yyyyMMddHHmmss'))
        Get-Desktop | Stop-Process -Force
        Stop-Service GourmelyPrint -Force
        net.exe stop spooler /y | Out-Host
        Stop-Remote
        # Windows can open the desktop again by itself.
        $closed = Start-Process $shell -ArgumentList '-NoProfile -Command "foreach ($i in 1..240) { Get-Process explorer -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep 1 }"' -PassThru -WindowStyle Hidden
        foreach ($i in 1..20) { if (!@(Get-Desktop).Count -and !@(Programs).Count) { break }; Start-Sleep -Milliseconds 500 }
        Check (!@(Get-Desktop).Count -and !@(Programs).Count) 'nobody is signed in and nothing prints'
        [void](Start-Process $shell -ArgumentList '-NoProfile -Command "Start-Sleep 15; Start-Service Spooler; Start-Service GourmelyPrint; Start-Service sshd"' -PassThru -WindowStyle Hidden)
        Step 'apagar-prender'
        Test-Said 'nadie ha entrado' 'the program is connected and nobody is signed in'
        Test-Said 'arranque (completo|rapido)' 'it read from Windows how the computer started'
        $notProved.Add('switching the computer off and on (a hosted machine cannot)')
        Step 'papel-2'
        Test-Papers 3 'nobody signed in'
        Step 'papel-2 si'
        $closed.Kill(); [void]$closed.WaitForExit(5000)
        Start-Process explorer; Start-Sleep -Seconds 6
        Step 'comprobar'
        Test-Said 'visita\.sh limpiar' 'the next step is to clean'
        Step 'limpiar'
        Check (@(@($ours) | Where-Object { Test-Path $_ }).Count -eq 4) 'the list deletes nothing'
        Step 'limpiar borrar'
        $left = @(@($ours) + 'C:\Users\Public\pantalla.ps1', 'C:\Users\Public\Desktop\Prueba.lnk' | Where-Object { Test-Path $_ })
        Check (!$left.Count -and !(Get-ScheduledTask -TaskName AvisoPantalla -ErrorAction SilentlyContinue)) "nothing of our trials is left [$($left -join ', ')]"
        Check (@($theirs | Where-Object { Test-Path $_ }).Count -eq 3) "what is not ours stays"
        # Just switched on: the service is not there yet, and that is not a fault.
        Stop-Service GourmelyPrint -Force
        [void](Start-Process $shell -ArgumentList '-NoProfile -Command "Start-Sleep 25; Start-Service GourmelyPrint"' -PassThru -WindowStyle Hidden)
        try { Step 'manana'; Test-Said 'todavía está arrancando' 'it waited for the service instead of ordering the way back' } catch {
            $bad = @($said -split "`n" | Where-Object { $_ -match '^\s*MAL ' })
            if (!$bad.Count -or @($bad | Where-Object { $_ -notmatch 'protección encendida' }).Count) { throw }
            $notProved.Add('mañana: the antivirus of a hosted machine is off')
        }
        Stop-Printer
        Assert-New 'after the visit'
    } elseif ($Road -eq 'ultimo') {
        # An antivirus takes the program and the whole folder of the installer.
        Stop-Service GourmelyPrint -Force
        foreach ($i in 1..20) { if (!@(Programs).Count) { break }; Start-Sleep -Milliseconds 500 }
        Remove-Item $exe -Force
        Remove-Item $root -Recurse -Force
        Step 'ultimo' 1
        Test-Said 'falló dos veces' 'the last resort is not the first'
        Step 'volver' 1
        Step 'volver otra' 1
        Test-Said 'Ahora «visita\.sh ultimo»' 'after two failures it says what is left'
        Step 'ultimo'
        Test-Said 'SALIDA DEL REGRESO: 0' 'the last resort ended with 0'
        Step 'papel-regreso'
        Test-Papers 1 'after the last resort'
        Step 'papel-regreso si'
        Stop-Printer
        $rows = @(Programs)
        Check ($rows.Count -eq 1 -and !(Service) -and (Get-FileHash $exe).Hash -eq $before.exe -and (Get-FileHash $config).Hash -eq $before.config) 'one program, the one of before, with its station'
        Check ($rows[0].SessionId -eq @(Get-Desktop)[0].SessionId -and (Invoke-CimMethod -InputObject $rows[0] -MethodName GetOwner).User -eq $env:USERNAME) 'on the desktop of its user'
        Check (Test-RunEntry) 'it opens again at the next sign-in'
        # And the next sign-in, as Windows does it.
        Stop-Process -Id $rows[0].ProcessId -Force; Start-Sleep -Seconds 2
        [void](Start-Process (Get-Item $run).GetValue('GourmelyPrint Bridge').Trim('"') -PassThru)
        foreach ($i in 1..60) { if ((Get-Who) -eq 'old') { break }; Start-Sleep -Milliseconds 500 }
        Check ((Get-Who) -eq 'old' -and (Test-Ticket) -eq 'one ticket') 'and prints one ticket'
    } elseif ($Road -eq 'corte') {
        Invoke-Freeze
        Step 'volver'
        Test-Said 'bien  versión: 0\.1\.9' 'asked again, it says that 0.1.9 is there'
        Step 'papel-regreso'
        Test-Papers 1 'after the freeze'
        Step 'papel-regreso si'
        Step 'limpiar'
        Step 'limpiar borrar'
        Check (!(Test-Path 'C:\Program Files\GourmelyPrint Visita')) 'nothing of the notice is left'
        Stop-Printer
        Assert-Old 'after the freeze'
    } else {
        # One night an antivirus takes the new program away, with nobody there.
        Stop-Service GourmelyPrint -Force
        foreach ($i in 1..20) { if (!@(Programs).Count) { break }; Start-Sleep -Milliseconds 500 }
        Remove-Item $exe -Force
        Check (!(Test-Path $exe) -and !@(Programs).Count) 'the new program is gone and nothing prints'
        Step 'manana' 1
        Test-Said 'pudo ser el antivirus' 'the look of the morning sees it and says what to do'
        # With the shop open it asks first: the notice covers the till.
        [void](Invoke-RestMethod 'http://127.0.0.1:18080/lab/abierto' -Method Post -Body '1' -ContentType 'text/plain')
        Step 'volver' 1
        Test-Said 'cóbrenle desde el celular' 'with the shop open it asks before covering the till'
        Check ((Phase) -eq 'done' -and !@(Get-ChildItem "$far\visita\corridas\volver*").Count) 'and nothing started'
        Step 'volver si'
        Test-Said 'SALIDA DEL REGRESO: 0' 'the exit code of the way back is shown'
        Test-Said 'SALEN SOLAS' 'it shows which orders come out by themselves'
        Test-Said 'YA NO SALEN' 'and which ones the server dropped'
        [void](Invoke-RestMethod 'http://127.0.0.1:18080/lab/abierto' -Method Post -Body '0' -ContentType 'text/plain')
        Test-Notice 'returning' 'returned' 'going back'
        Step 'papel-regreso'
        Test-Papers 1 'after going back'
        Step 'papel-regreso si'
        Step 'instalar' 1
        Test-Said 'se volvi' 'it does not install again by accident'
        Stop-Printer
        Assert-Old 'after going back'
        $row = @(Programs)[0]
        Check ($row.SessionId -eq @(Get-Desktop)[0].SessionId -and (Invoke-CimMethod -InputObject $row -MethodName GetOwner).User -eq $env:USERNAME) 'the previous program is open on the desktop of its user, not in the remote session'
    }
    Check (!@(Get-ScheduledTask | Where-Object TaskName -like 'VisitaAlex*').Count) 'no task of the visit is left'
    Check (!@(Get-ChildItem "$keep\registro" -File | Where-Object { $text = Get-Content -Raw $_.FullName; $text -and @($secrets | Where-Object { $text.Contains($_) }).Count }).Count) 'the record of the visit has no secret'
} catch {
    Say "FAILED: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
    try { Show-Log } catch { Say "no state: $($_.Exception.Message)" }
    foreach ($file in Get-ChildItem "$far\visita\corridas" -File -ErrorAction SilentlyContinue | Where-Object Extension -ne '.papel') { Show-File $file.FullName 40 }
    foreach ($file in "$keep\server.log", "$keep\server.err", "$keep\papers.txt", "$keep\instalar-1.txt", "$keep\volver-1.txt") { Show-File $file 40 }
    Get-ScheduledTask | Where-Object TaskName -like 'VisitaAlex*' | ForEach-Object { Say "task $($_.TaskName) $($_.State) last=$((Get-ScheduledTaskInfo $_).LastTaskResult)" }
    Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 15 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  ssh $($_.TimeCreated.ToString('HH:mm:ss')) $($_.Message)" }
    throw
} finally {
    $times | ForEach-Object { Say "time  $_" }
    $notProved | ForEach-Object { Say "NOT PROVED HERE  $_" }
    if ($closed -and !$closed.HasExited) { $closed.Kill() }
    try { Stop-Camera } catch { Say 'the camera did not stop' }
    try { Stop-Printer } catch { Say 'the printer did not stop' }
    if (!$server.HasExited) { $server.Kill() }
    [IO.File]::WriteAllLines("$keep\times.txt", [string[]](@($times) + @($notProved | ForEach-Object { "NOT PROVED HERE  $_" })))
}
Say "The visit passed on Windows, road «$Road»."
# Otherwise the job ends with the code of the last program that was called.
exit 0
