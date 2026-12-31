# The notice of the visit. Runs as the person who is signed in, on every screen,
# above everything, from before the first change until a while after the end.
# It looks at the screen itself: every second it writes down on how many screens
# its own colours are really there. Windows PowerShell 5.1.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Namespace Visita -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
[DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int t, uint flags);
'@
[void][Visita.Win]::SetProcessDPIAware()
$words = @{
    'instalando'  = @('NO APAGUEN ESTE COMPUTADOR', 'Estamos instalando el programa de impresión.', 'Esta pantalla se cierra sola.')
    'volviendo'   = @('NO APAGUEN ESTE COMPUTADOR', 'Estamos dejando el programa de impresión de antes.', 'Esta pantalla se cierra sola.')
    'listo'       = @('LISTO', 'Ya se puede usar el computador. Las comandas y los recibos salen como siempre.', '')
    'regreso'     = @('YA SE PUEDE USAR', 'Quedó funcionando el programa de impresión de antes. No hay que hacer nada.', '')
    'sin-cambios' = @('YA SE PUEDE USAR', 'La instalación no terminó. Estamos pendientes.', '')
}
$back = [Drawing.ColorTranslator]::FromHtml('#2b1b12')
# The band at the bottom: amber while nobody may switch off, green when it ended.
$amber = [Drawing.ColorTranslator]::FromHtml('#e0912f')
$green = [Drawing.ColorTranslator]::FromHtml('#4f9d69')
$orders = Join-Path $PSScriptRoot 'estado.txt'
$record = Join-Path $PSScriptRoot 'visto\visto.txt'
function Read-Order { try { [IO.File]::ReadAllText($orders).Trim() -split '\|' } catch { @('', '') } }
function New-Notice($Screen) {
    $b = $Screen.Bounds
    $form = New-Object Windows.Forms.Form
    $form.FormBorderStyle = 'None'; $form.StartPosition = 'Manual'; $form.Bounds = $b
    $form.TopMost = $true; $form.ShowInTaskbar = $false; $form.ControlBox = $false; $form.BackColor = $back
    $sizes = 0.054, 0.028, 0.019; $tops = 0.32, 0.53, 0.84; $heights = 0.2, 0.16, 0.06; $colors = '#ffffff', '#f1e4d6', '#c9ae93'
    for ($i = 0; $i -lt 3; $i++) {
        $label = New-Object Windows.Forms.Label
        $label.Name = "line$i"; $label.AutoSize = $false; $label.TextAlign = 'MiddleCenter'
        $label.ForeColor = [Drawing.ColorTranslator]::FromHtml($colors[$i])
        $label.Font = New-Object Drawing.Font('Segoe UI', [single]($b.Width * $sizes[$i] * 0.8), $(if ($i) { 'Regular' } else { 'Bold' }), 'Pixel')
        $label.Bounds = New-Object Drawing.Rectangle([int]($b.Width * 0.06), [int]($b.Height * $tops[$i]), [int]($b.Width * 0.88), [int]($b.Height * $heights[$i]))
        $form.Controls.Add($label)
    }
    $band = New-Object Windows.Forms.Panel
    $band.Name = 'band'; $band.Bounds = New-Object Drawing.Rectangle(0, [int]($b.Height * 0.98), $b.Width, ($b.Height - [int]($b.Height * 0.98)))
    $form.Controls.Add($band)
    # Alt+F4 does not close it. It leaves by itself, below.
    $form.Add_FormClosing({ if (!$script:leave -and $_.CloseReason -eq 'UserClosing') { $_.Cancel = $true } })
    $form
}
function Set-Word([string]$Word) {
    foreach ($form in $script:forms) {
        for ($i = 0; $i -lt 3; $i++) { $form.Controls["line$i"].Text = $words[$Word][$i] }
        $form.Controls['band'].BackColor = if ($Word -in 'instalando', 'volviendo') { $amber } else { $green }
    }
    $script:word = $Word
}
function Test-Colour($Canvas, $Dot, [int]$X, [int]$Y, $Wanted) {
    $Canvas.CopyFromScreen($X, $Y, 0, 0, $Dot.Size)
    $c = $Dot.GetPixel(0, 0)
    [Math]::Abs($c.R - $Wanted.R) -le 8 -and [Math]::Abs($c.G - $Wanted.G) -le 8 -and [Math]::Abs($c.B - $Wanted.B) -le 8
}
# On how many screens is it really on top? Six places of the background and the band.
function Get-Seen {
    $dot = New-Object Drawing.Bitmap(1, 1); $canvas = [Drawing.Graphics]::FromImage($dot); $seen = 0
    try {
        foreach ($form in $script:forms) {
            $b = $form.Bounds; $good = $true
            foreach ($x in 0.02, 0.5, 0.98) { foreach ($y in 0.06, 0.75) { if (!(Test-Colour $canvas $dot ($b.Left + [int]($b.Width * $x)) ($b.Top + [int]($b.Height * $y)) $back)) { $good = $false } } }
            if (!(Test-Colour $canvas $dot ($b.Left + [int]($b.Width * 0.5)) ($b.Top + [int]($b.Height * 0.99)) $form.Controls['band'].BackColor)) { $good = $false }
            if ($good) { $seen++ }
        }
    } finally { $canvas.Dispose(); $dot.Dispose() }
    $seen
}
$script:leave = $false; $script:gone = $null
$script:forms = @(foreach ($screen in [Windows.Forms.Screen]::AllScreens) { New-Notice $screen })
Set-Word $(if ($words.ContainsKey((Read-Order)[0])) { (Read-Order)[0] } else { 'instalando' })
$script:started = [datetime]::Now
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
    $order = @(Read-Order)
    # First of all, whether it must leave. Nothing below may keep it on the till:
    # not a full disk, not a missing folder, not the death of whoever put it up.
    $alive = $false
    try { $alive = $order.Count -eq 2 -and [int]$order[1] -gt 4 -and (Get-Process -Id ([int]$order[1]) -ErrorAction Stop).ProcessName -like 'p*w*sh*' } catch { $alive = $false }
    if ($alive) { $script:gone = $null } elseif (!$script:gone) { $script:gone = [datetime]::Now }
    if ($order[0] -eq 'fin' -or ($script:gone -and ([datetime]::Now - $script:gone).TotalSeconds -gt 20) -or ([datetime]::Now - $script:started).TotalMinutes -gt 30) {
        $script:leave = $true; [Windows.Forms.Application]::Exit(); return
    }
    try {
        if ($order[0] -ne $script:word -and $words.ContainsKey($order[0])) { Set-Word $order[0]; foreach ($form in $script:forms) { $form.Refresh() } }
        # Above whatever opened after it, without taking the keyboard.
        foreach ($form in $script:forms) { [void][Visita.Win]::SetWindowPos($form.Handle, [IntPtr](-1), 0, 0, 0, 0, 0x53) }
        # Windows needs a moment to paint before the look.
        Start-Sleep -Milliseconds 80
        [IO.File]::AppendAllText($record, "$([datetime]::Now.ToString('HH:mm:ss'))|$($script:word)|$(Get-Seen)/$($script:forms.Count)`r`n")
    } catch { return }
})
foreach ($form in $script:forms) { $form.Show() }
$timer.Start()
[Windows.Forms.Application]::Run()
