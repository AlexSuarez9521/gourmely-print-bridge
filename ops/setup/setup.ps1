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

# Run only from a folder that no normal user can change.
if ($PSScriptRoot -ne $SetupRoot) {
    if ($Resume -or $GoBack) { throw 'Usa el instalador que ya está en este computador.' }
    Assert-Kit $PSScriptRoot
    $previous = Read-State
    if ($previous -and $previous.Phase -notin '', 'prepared', 'done', 'returned') {
        Write-Host 'Una instalación anterior no terminó. Se está terminando sola; espera cinco minutos y vuelve a intentarlo.'
        exit 1
    }
    if ($previous -and $previous.Phase -eq 'done' -and (Get-Edition).Kind -eq 'service' -and
        [version](Get-Edition).Version -ge [version][IO.File]::ReadAllText("$PSScriptRoot\version.txt").Trim()) {
        Write-Host 'GourmelyPrint ya está instalado y al día.'
        exit 0
    }
    Remove-Task $ResumeTask
    $new = "$SetupRoot.nuevo"
    foreach ($folder in $new, $SetupRoot) {
        if (Test-Path -LiteralPath $folder) {
            if ((Get-Item -LiteralPath $folder -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Carpeta inesperada. Escribe a soporte.' }
            Remove-Item -LiteralPath $folder -Recurse -Force
        }
    }
    $private = New-Object Security.AccessControl.DirectorySecurity
    $private.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
    [void][IO.Directory]::CreateDirectory($new, $private)
    foreach ($name in $KitFiles + 'SHA256SUMS') { [IO.File]::Copy("$PSScriptRoot\$name", "$new\$name") }
    foreach ($extra in Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'respaldo-*.msi') { [IO.File]::Copy($extra.FullName, "$new\$($extra.Name)") }
    # The copies, not the originals, are what runs from here on.
    Assert-Kit $new
    [IO.Directory]::Move($new, $SetupRoot)
    & $home32 -NoProfile -ExecutionPolicy Bypass -File "$SetupRoot\setup.ps1"
    exit $LASTEXITCODE
}

Assert-Kit
. "$SetupRoot\history.ps1"
. "$SetupRoot\flow.ps1"
# One at a time: the person's window, the task, or nobody.
try { $lock = [IO.File]::Open("$SetupRoot\setup.lock", 'OpenOrCreate', 'ReadWrite', 'None') }
catch { if ($Resume) { exit 0 }; Write-Host 'El instalador ya está trabajando.'; exit 1 }
try {
    if ($Resume) { Write-SetupLog "resume-$(@(Invoke-Resume)[-1])"; exit 0 }
    $result = if ($GoBack) { @(Invoke-GoBack)[-1] } else { @(Invoke-Setup)[-1] }
    switch ($result) {
        'done' { Write-Host 'Listo. GourmelyPrint quedó instalado y va a imprimir desde que se encienda el computador.' }
        'already' { Write-Host 'GourmelyPrint ya está instalado y al día.' }
        'returned' { Write-Host "Quedó funcionando la versión anterior. El motivo está en $SetupRoot\setup.log" }
    }
    if ($result -eq 'returned' -and !$GoBack) { exit 10 }
    if ($result -eq 'done' -and !(Get-StationSettings).Paired -and [Environment]::UserInteractive) {
        Start-Process -FilePath $ProgramExe -ArgumentList '--connect'
    }
    exit 0
} catch {
    Write-SetupLog 'stopped' $_
    Set-Notice 'sin-cambios'
    Write-Host $_.Exception.Message
    if (Get-ScheduledTask -TaskName $ResumeTask -TaskPath '\' -ErrorAction SilentlyContinue) {
        Write-Host 'El computador sigue terminando solo. No lo apagues; revisa en cinco minutos.'
    }
    exit 1
} finally { $lock.Dispose() }
