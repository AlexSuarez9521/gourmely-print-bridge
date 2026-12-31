# The big notice while GourmelyPrint is being installed. Runs as the person who
# is signed in, reads one word from a file and always closes by itself.
[CmdletBinding()]param([string]$Picture, [string]$Word = 'instalando')
$ErrorActionPreference = 'Stop'
# The modules of this Windows, whoever opened it (see machine.ps1).
if ($env:SystemRoot) { $env:PSModulePath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules;$env:ProgramFiles\WindowsPowerShell\Modules" }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$words = @{
    'instalando'  = @('NO APAGUEN ESTE COMPUTADOR', 'Estamos instalando el programa de impresión. Tarda unos cinco minutos.', 'Esta pantalla se cierra sola.')
    'listo'       = @('LISTO', 'Ya se puede usar el computador. Las comandas y los recibos salen como siempre.', '')
    'regreso'     = @('YA SE PUEDE USAR', 'Quedó funcionando el programa de impresión de antes. No hay que hacer nada.', '')
    'sin-cambios' = @('YA SE PUEDE USAR', 'La instalación no terminó. Avísale a soporte de GourmelyHub.', '')
}

function New-NoticeForm([Drawing.Rectangle]$Bounds, [string]$Word) {
    $form = New-Object Windows.Forms.Form
    $form.FormBorderStyle = 'None'
    $form.StartPosition = 'Manual'
    $form.Bounds = $Bounds
    $form.TopMost = $true
    $form.ShowInTaskbar = $false
    $form.BackColor = [Drawing.ColorTranslator]::FromHtml('#2b1b12')
    $sizes = 0.054, 0.028, 0.019
    $tops = 0.32, 0.53, 0.84
    $heights = 0.2, 0.16, 0.06
    $colors = '#ffffff', '#f1e4d6', '#c9ae93'
    for ($i = 0; $i -lt 3; $i++) {
        $label = New-Object Windows.Forms.Label
        $label.Name = "line$i"
        $label.AutoSize = $false
        $label.TextAlign = 'MiddleCenter'
        $label.ForeColor = [Drawing.ColorTranslator]::FromHtml($colors[$i])
        # From the width: 1366 pixels in an old till, 3840 in a new one.
        $label.Font = New-Object Drawing.Font('Segoe UI', [single]($Bounds.Width * $sizes[$i] * 0.8), $(if ($i) { 'Regular' } else { 'Bold' }), 'Pixel')
        $label.Bounds = New-Object Drawing.Rectangle([int]($Bounds.Width * 0.06), [int]($Bounds.Height * $tops[$i]), [int]($Bounds.Width * 0.88), [int]($Bounds.Height * $heights[$i]))
        $form.Controls.Add($label)
    }
    Set-NoticeWord $form $Word
    # Anybody who really needs the computer can leave with Esc.
    $form.KeyPreview = $true
    $form.Add_KeyDown({ if ($_.KeyCode -eq 'Escape') { [Windows.Forms.Application]::Exit() } })
    $form
}
function Set-NoticeWord($Form, [string]$Word) {
    for ($i = 0; $i -lt 3; $i++) { $Form.Controls["line$i"].Text = $words[$Word][$i] }
}

if ($Picture) {
    # Windows does not draw a window larger than the screen.
    $screen = [Windows.Forms.Screen]::PrimaryScreen.Bounds
    $form = New-NoticeForm $screen $Word
    $bitmap = New-Object Drawing.Bitmap($screen.Width, $screen.Height)
    # The labels only exist for Windows once the form has been shown.
    $form.Show()
    [Windows.Forms.Application]::DoEvents()
    $form.DrawToBitmap($bitmap, (New-Object Drawing.Rectangle(0, 0, $screen.Width, $screen.Height)))
    $bitmap.Save($Picture, [Drawing.Imaging.ImageFormat]::Png)
    $bitmap.Dispose(); $form.Dispose()
    return
}

$file = Join-Path $PSScriptRoot 'estado.txt'
$script:forms = @(foreach ($screen in [Windows.Forms.Screen]::AllScreens) { New-NoticeForm $screen.Bounds 'instalando' })
$script:started = [datetime]::UtcNow
$script:closing = $null
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    try {
        $now = [datetime]::UtcNow
        $word = [IO.File]::ReadAllText($file).Trim()
        # The installer rewrites the file every few seconds. If it stops, or if
        # this takes far too long, the notice leaves; it never stays in the way.
        $silent = ($now - [IO.File]::GetLastWriteTimeUtc($file)).TotalSeconds
        if ($words.ContainsKey($word) -and $word -ne 'instalando' -and !$script:closing) {
            foreach ($form in $script:forms) { Set-NoticeWord $form $word }
            $script:closing = $now.AddSeconds(12)
        }
        if (($script:closing -and $now -gt $script:closing) -or $silent -gt 240 -or ($now - $script:started).TotalMinutes -gt 20) {
            [Windows.Forms.Application]::Exit()
        }
    } catch { if (([datetime]::UtcNow - $script:started).TotalSeconds -gt 30) { [Windows.Forms.Application]::Exit() } }
})
foreach ($form in $script:forms) { $form.Show() }
$timer.Start()
[Windows.Forms.Application]::Run()
