$ErrorActionPreference='SilentlyContinue'
$m=Get-MpComputerStatus; "DEFENDER=$($m.AMRunningMode)"; "PROTECCION=$($m.RealTimeProtectionEnabled)"; "FIRMAS_DIAS=$($m.AntivirusSignatureAge)"
"ANTIVIRUS=$(@(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct | ForEach-Object displayName) -join ', ')"
$c='HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion'
"REINICIO_PENDIENTE=$((Test-Path "$c\Component Based Servicing\RebootPending") -or (Test-Path "$c\WindowsUpdate\Auto Update\RebootRequired"))"
"DESHACER=$(@(Get-ChildItem 'C:\Config.Msi' -Force -Filter '*.rbs').Count)"
"FIN=1"
