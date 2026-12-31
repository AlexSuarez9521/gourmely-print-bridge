# Lab only. Somebody who looks at the screen: twice a second it writes down what
# is really there, and keeps a picture every time that it changes.
param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Stop)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
. "$PSScriptRoot/lab-look.ps1"
$area = [Windows.Forms.Screen]::PrimaryScreen.Bounds
$image = [Drawing.Bitmap]::new($area.Width, $area.Height)
$canvas = [Drawing.Graphics]::FromImage($image)
$last = ''; $kept = 0
while (!(Test-Path $Stop)) {
    $now = [datetime]::Now
    try {
        $canvas.CopyFromScreen($area.Left, $area.Top, 0, 0, $area.Size)
        $dots = foreach ($place in Get-LookPlaces) { $image.GetPixel([int]($area.Width * $place[0]), [int]($area.Height * $place[1])) }
        $what = Get-LookName $dots
    } catch { $what = 'no-picture' }
    [IO.File]::AppendAllText("$Folder\screen.txt", "$($now.ToString('HH:mm:ss.fff'))|$what`n")
    if ($what -ne $last -and $what -ne 'no-picture' -and $kept -lt 30) { $image.Save("$Folder\$($now.ToString('HHmmss'))-$what.png"); $kept++ }
    $last = $what
    Start-Sleep -Milliseconds 400
}
