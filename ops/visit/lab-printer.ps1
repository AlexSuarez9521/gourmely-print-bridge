# Lab only. The paper of a printer that does not exist: takes each job out of
# the paused queue, a second after it arrived, and writes down what it was.
param([Parameter(Mandatory)][string]$Out, [Parameter(Mandatory)][string]$Stop)
$ErrorActionPreference = 'SilentlyContinue'
$seen = @{}
while (!(Test-Path $Stop)) {
    foreach ($queue in 'CAJA', 'cocina', 'tirilla 58') {
        foreach ($job in @(Get-PrintJob -PrinterName $queue)) {
            if (!$job -or $seen["$queue $($job.Id)"]) { continue }
            $seen["$queue $($job.Id)"] = $true
            Start-Sleep -Seconds 1
            $text = ''
            foreach ($file in Get-ChildItem "$env:SystemRoot\System32\spool\PRINTERS" -Filter ('*{0:D5}.SPL' -f [int]$job.Id)) {
                $stream = [IO.File]::Open($file.FullName, 'Open', 'Read', [IO.FileShare]'ReadWrite, Delete')
                if ($stream) { $text = [IO.StreamReader]::new($stream, [Text.Encoding]::ASCII).ReadToEnd(); $stream.Dispose() }
            }
            $title = if ($text -match '(PAPEL|DESPUES DE PRENDER|PROGRAMA DE ANTES|DEL SERVIDOR)[A-Z0-9 ]*') { $Matches[0] } else { '?' }
            [IO.File]::AppendAllText($Out, "$(Get-Date -Format 'HH:mm:ss')|$queue|$($job.Size)|$(if ($text) { $text.Contains('NO PREPARAR') } else { 'unread' })|$title`n")
            Remove-PrintJob -PrinterName $queue -ID $job.Id
        }
    }
    Start-Sleep -Milliseconds 400
}
