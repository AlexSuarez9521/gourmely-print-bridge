$ErrorActionPreference='SilentlyContinue'
"AHORA=$(Get-Date -Format 'yyyyMMddHHmmss')"
$o=Get-CimInstance Win32_OperatingSystem; "WINDOWS=$($o.Caption) $($o.BuildNumber)"; "ARRANQUE=$($o.LastBootUpTime.ToString('dd HH:mm:ss'))"
"USUARIO=$(@(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | ForEach-Object { (Invoke-CimMethod -InputObject $_ -MethodName GetOwner).User }) -join ',')"
"ESCRITORIOS=$(@(Get-Process explorer).Count)"
"SERVICIO=$((Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'").State)"
$h=curl.exe -s -m 5 --resolve localhost.gourmelyhub.busticco.com:8181:127.0.0.1 https://localhost.gourmelyhub.busticco.com:8181/health | ConvertFrom-Json
"VERSION=$($h.version)"; "CONECTADO=$($h.relay.connected)"; "FALLIDOS=$($h.relay.jobs_failed)"
"PROGRAMAS=$(@(Get-Process print-bridge).Count)"
"EXE=$((Get-FileHash 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe').Hash)"
foreach($p in @(Get-Printer)){ $k=switch($p.Name){'CAJA'{'COLA_CAJA'}'cocina'{'COLA_COCINA'}'tirilla 58'{'COLA_TIRILLA'}default{''}}
 $n=@(Get-PrintJob -PrinterName $p.Name).Count; if($k){"$k=$n $($p.PrinterStatus)"}elseif($n){"OTRA_COLA=$($p.Name): $n"} }
"TAREAS_PRUEBA=$(@(Get-ScheduledTask | Where-Object TaskName -like 'GourmelyPrint-Trial*').Count)"
"TAREA_SETUP=$(@(Get-ScheduledTask | Where-Object TaskName -eq 'GourmelyPrint Setup').Count)"
"DISCO_GB=$([math]::Floor((Get-PSDrive C).Free/1GB))"
$b=@(Get-CimInstance Win32_Battery); "CORRIENTE=$(if(!$b.Count){'enchufado (sin bateria)'}elseif($b[0].BatteryStatus -eq 1){'BATERIA'}else{'enchufado'})"
"FIN=1"
