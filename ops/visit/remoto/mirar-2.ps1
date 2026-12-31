$ErrorActionPreference='SilentlyContinue'
$m=Get-MpComputerStatus; "DEFENDER=$($m.AMRunningMode)"; "PROTECCION=$($m.RealTimeProtectionEnabled)"; "FIRMAS_DIAS=$($m.AntivirusSignatureAge)"
"ANTIVIRUS=$(@(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct | ForEach-Object displayName) -join ', ')"
$c='HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion'
"REINICIO_PENDIENTE=$((Test-Path "$c\Component Based Servicing\RebootPending") -or (Test-Path "$c\WindowsUpdate\Auto Update\RebootRequired"))"
"DESHACER=$(@(Get-ChildItem 'C:\Config.Msi' -Force -Filter '*.rbs').Count)"
$i=Get-Item "$c\Installer\UserData\S-1-5-18\Components"; "PIEZAS=$($i.SubKeyCount)"; if($i){$i.Close()}
$u=Get-Item "$c\Uninstall"; "PROGRAMAS_INSTALADOS=$($u.SubKeyCount)"; if($u){$u.Close()}
$o=Get-CimInstance Win32_OperatingSystem; "MEMORIA_MB=$([int]($o.TotalVisibleMemorySize/1024))"; "MEMORIA_LIBRE_MB=$([int]($o.FreePhysicalMemory/1024))"
"PROCESADORES=$((Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors)"
"FIN=1"
