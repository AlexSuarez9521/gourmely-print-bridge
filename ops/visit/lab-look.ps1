# Lab only. What the screen shows, by its colours, and whether the notice was
# there all the time. Pure functions: tests/visit-lab.test.mjs runs them anywhere.
# Six places of the background and, last, the band at the bottom.
function Get-LookPlaces { foreach ($x in 0.02, 0.5, 0.98) { foreach ($y in 0.06, 0.75) { , @($x, $y) } }; , @(0.5, 0.99) }
function Test-LookColour($Dot, [string]$Hex) {
    $far = 0
    foreach ($i in 0..2) { $far = [Math]::Max($far, [Math]::Abs((@($Dot.R, $Dot.G, $Dot.B)[$i]) - [Convert]::ToInt32($Hex.Substring($i * 2, 2), 16))) }
    $far -le 8
}
function Get-LookName($Dots) {
    $dots = @($Dots)
    if ($dots.Count -ne 7) { return 'no-picture' }
    if (!@($dots[0..5] | Where-Object { !(Test-LookColour $_ '2b1b12') }).Count) {
        if (Test-LookColour $dots[6] 'e0912f') { return 'working' }
        if (Test-LookColour $dots[6] '4f9d69') { return 'ready' }
        return 'notice-of-the-installer'
    }
    if (!@($dots[0..5] | Where-Object { !(Test-LookColour $_ '1f6feb') }).Count) { return 'browser' }
    'other'
}
# $First: the first change of the installer. $Last: when it ended. Returns what
# is wrong, one line each; nothing means that the notice did its work.
function Get-NoticeFaults([string[]]$Rows, [datetime]$First, [datetime]$Last) {
    $seen = @(foreach ($row in $Rows) { $at, $what = $row -split '\|'; if ($what) { [pscustomobject]@{ At = $First.Date + [timespan]::Parse($at); What = $what } } })
    $before = @($seen | Where-Object { $_.What -eq 'working' -and $_.At -lt $First })
    if (!$before.Count) { "it was not on the screen before the first change ($($First.ToString('HH:mm:ss')))" }
    $during = @($seen | Where-Object { $_.At -ge $First -and $_.At -le $Last })
    if (!$during.Count) { 'nobody looked while the installer worked' }
    $bad = @($during | Where-Object { $_.What -notin 'working', 'notice-of-the-installer' })
    if ($bad.Count) { "something else was on the screen while the installer worked: $($bad[0].What) at $($bad[0].At.ToString('HH:mm:ss')), $($bad.Count) of $($during.Count) looks" }
    $ready = @($seen | Where-Object { $_.What -eq 'ready' -and $_.At -ge $Last })
    $long = if ($ready.Count) { ($ready[-1].At - $ready[0].At).TotalSeconds } else { 0 }
    if ($long -lt 6) { "«LISTO» was on the screen for $([int]$long) seconds" }
    if ($ready.Count) {
        $between = @($seen | Where-Object { $_.At -gt $Last -and $_.At -lt $ready[0].At -and $_.What -notin 'working', 'notice-of-the-installer' })
        if ($between.Count) { "it went away before «LISTO»: $($between[0].What)" }
    }
}
