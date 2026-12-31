# Lab only. How the machine itself is, every few seconds, for the day on which it
# stops answering: the last line says what it was short of.
param([Parameter(Mandatory)][string]$Out, [Parameter(Mandatory)][string]$Stop)
$ErrorActionPreference = 'SilentlyContinue'
$before = @{}
while (!(Test-Path $Stop)) {
    $all = @(Get-Process)
    $busy = $all | ForEach-Object { $used = [double]$_.TotalProcessorTime.TotalSeconds; [pscustomobject]@{ Name = $_.ProcessName; Used = $used - [double]$before["$($_.Id)"] }; $before["$($_.Id)"] = $used } | Sort-Object Used -Descending | Select-Object -First 3
    $net = $false
    try { $wire = [Net.Sockets.TcpClient]::new(); $net = $wire.ConnectAsync('github.com', 443).Wait(3000); $wire.Dispose() } catch { $net = $false }
    $free = [int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1024)
    $runner = @($all | Where-Object ProcessName -match '^Runner\.|hosted-compute|provisioner' | ForEach-Object ProcessName | Sort-Object -Unique) -join ','
    $line = "$(Get-Date -Format 'HH:mm:ss')|free=${free}MB|processes=$($all.Count)|handles=$(($all | Measure-Object HandleCount -Sum).Sum)|github=$net|runner=$runner|antivirus=$((Get-Service WinDefend).Status)|busy=$(@($busy | ForEach-Object { "$($_.Name):$([Math]::Round($_.Used, 1))" }) -join ',')"
    [IO.File]::AppendAllText($Out, "$line`n")
    Start-Sleep -Seconds 4
}
