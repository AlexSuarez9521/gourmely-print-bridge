# GourmelyPrint, instalación definitiva. Windows PowerShell 5.1.
#
#   Instalar GourmelyPrint.cmd      doble clic en el local
#   setup.ps1                       el mismo comando desde una sesión remota elevada
#   setup.ps1 -GoBack               volver a la versión anterior, solo si alguien lo pide
#
# Exit code: 0 installed or already installed, 10 the previous version is back,
# 1 nothing was changed (the message says why) or the task is still finishing.
[CmdletBinding()]param([switch]$Resume, [switch]$GoBack)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
# The modules of this Windows, whoever opened it (see machine.ps1).
if ($env:SystemRoot) { $env:PSModulePath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules;$env:ProgramFiles\WindowsPowerShell\Modules" }
$options = @()
if ($Resume) { $options += '-Resume' }
if ($GoBack) { $options += '-GoBack' }
$home32 = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
if (![Environment]::Is64BitProcess -or $PSVersionTable.PSEdition -ne 'Desktop') { throw 'Abre el instalador con doble clic en «Instalar GourmelyPrint».' }
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (!$me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $line = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" $options"
    $elevated = Start-Process -FilePath $home32 -ArgumentList $line -Verb RunAs -PassThru -Wait
    switch ($elevated.ExitCode) {
        0 { Write-Host 'Listo. GourmelyPrint está instalado.' }
        10 { Write-Host 'Quedó funcionando la versión anterior. Avísale a soporte de GourmelyHub.' }
        default { Write-Host 'No se instaló. Avísale a soporte de GourmelyHub.' }
    }
    exit $elevated.ExitCode
}
. "$PSScriptRoot\machine.ps1"
if (!$Resume -and !$GoBack) { Assert-Commands }

$installed = "$SetupRoot\setup.ps1"
function Exit-With([int]$Code, [string]$Text) { Write-Host $Text; if ($lock) { $lock.Dispose() }; exit $Code }

# ---- the package that somebody downloaded or copied --------------------------
# Run only from a folder that no normal user can change.
if ($PSScriptRoot -ne $SetupRoot) {
    if ($Resume -or $GoBack) { throw 'Usa el instalador que ya está en este computador.' }
    Assert-Kit $PSScriptRoot
    $lock = Enter-Setup
    if (!$lock) { Exit-With 1 'El instalador ya está trabajando. Espera a que termine.' }
    # What a power cut or a closed window left half done ends first, now.
    for ($i = 0; $i -lt 4; $i++) {
        $state = Read-State
        if (!$state -or $state.Phase -in 'done', 'returned' -or ![IO.File]::Exists($installed)) { break }
        Write-Host 'Terminando una instalación anterior...'
        $lock.Dispose()
        & $home32 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installed -Resume
        Start-Sleep -Seconds 5
        $lock = Enter-Setup
        if (!$lock) { Exit-With 1 'El computador está terminando solo. Espera cinco minutos y vuelve a intentarlo.' }
    }
    $edition = Get-Edition
    if ($edition.Kind -eq 'service' -and [version]$edition.Version -ge [version][IO.File]::ReadAllText("$PSScriptRoot\version.txt").Trim() -and
        [IO.File]::Exists($installed)) {
        $lock.Dispose()
        & $home32 -NoProfile -ExecutionPolicy Bypass -File $installed
        exit $LASTEXITCODE
    }
    Remove-Task $ResumeTask
    $new = "$SetupRoot.nuevo"
    if (Test-Path -LiteralPath $new) { Remove-Folder $new }
    $private = New-Object Security.AccessControl.DirectorySecurity
    $private.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
    [void][IO.Directory]::CreateDirectory($new, $private)
    foreach ($name in $KitFiles + 'SHA256SUMS') { [IO.File]::Copy("$PSScriptRoot\$name", "$new\$name") }
    foreach ($extra in Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'respaldo-*.msi') { [IO.File]::Copy($extra.FullName, "$new\$($extra.Name)") }
    # The previous attempt may hold the only good copy of the old package and
    # the only list of how the old program used to start.
    if ([IO.File]::Exists("$SetupRoot\anterior.msi")) { [IO.File]::Copy("$SetupRoot\anterior.msi", "$new\respaldo-anterior.msi", $true) }
    if ([IO.Directory]::Exists("$SetupRoot\arranque-anterior")) { Copy-Item -LiteralPath "$SetupRoot\arranque-anterior" -Destination $new -Recurse }
    # The copies, not the originals, are what runs from here on.
    Assert-Kit $new
    if (Test-Path -LiteralPath $SetupRoot) { Remove-Folder $SetupRoot }
    [IO.Directory]::Move($new, $SetupRoot)
    $lock.Dispose()
    & $home32 -NoProfile -ExecutionPolicy Bypass -File $installed
    exit $LASTEXITCODE
}

# ---- the installer on this computer ------------------------------------------
. "$SetupRoot\flow.ps1"
# On the way back a missing or damaged file of the kit is not a reason to stop.
if (!$Resume -and !$GoBack) { Assert-Kit }
try { . "$SetupRoot\history.ps1" } catch { Write-SetupLog 'no-history' $_ }
$lock = Enter-Setup
if (!$lock) {
    if ($Resume) { exit 0 }
    Exit-With 1 'El instalador ya está trabajando. Espera a que termine.'
}
try {
    if ($Resume) { Write-SetupLog "resume-$(@(Invoke-Resume)[-1])"; exit 0 }
    $result = if ($GoBack) { @(Invoke-GoBack)[-1] } else { @(Invoke-Setup)[-1] }
    switch ($result) {
        'done' { Write-Host 'Listo. GourmelyPrint quedó instalado y va a imprimir desde que se encienda el computador.' }
        'already' { Write-Host 'GourmelyPrint ya está instalado y al día.' }
        'returned' { Write-Host "Quedó funcionando la versión anterior. El detalle está en $SetupRoot\setup.log" }
    }
    if ($result -eq 'returned' -and !$GoBack) { exit 10 }
    if ($result -eq 'done' -and !(Get-StationSettings).Paired -and [Environment]::UserInteractive) {
        Start-Process -FilePath $ProgramExe -ArgumentList '--connect'
    }
    exit 0
} catch {
    Write-SetupLog 'stopped' $_
    Write-Host $_.Exception.Message
    if (Get-ScheduledTask -TaskName $ResumeTask -TaskPath '\' -ErrorAction SilentlyContinue) {
        Write-Host 'El computador sigue terminando solo cada minuto. No lo apagues; revisa en cinco minutos.'
    } else { Set-Notice 'sin-cambios' }
    exit 1
} finally { $lock.Dispose() }
