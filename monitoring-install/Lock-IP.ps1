# Lock-IP.ps1 - keep this Windows machine on the IP it has now.
# Finds the network card that holds the default route, shows its current
# DHCP address, gateway and DNS, asks once, then sets the same values as a
# fixed IP. Run as Administrator. One line, works in cmd or PowerShell:
#   powershell -ep bypass -c "iwr -useb https://raw.githubusercontent.com/oxrex56-art/bdokit/main/monitoring-install/Lock-IP.ps1 -OutFile $env:TEMP\Lock-IP.ps1; & $env:TEMP\Lock-IP.ps1"
param([switch]$Yes)
$ErrorActionPreference = 'Stop'

function Done([string]$m, [string]$c = 'Gray') { Write-Host $m -ForegroundColor $c; if ($Host.Name -eq 'ConsoleHost') { Read-Host "`nPress Enter to close" | Out-Null }; exit }

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Done 'Run this as Administrator (right-click cmd or PowerShell > Run as administrator).' 'Red'
}

$route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1
if (-not $route) { Done 'No default gateway found. Check the network cable or adapter first.' 'Red' }
$if = $route.InterfaceIndex
$gw = $route.NextHop
$alias = (Get-NetAdapter -InterfaceIndex $if).Name
$addr = Get-NetIPAddress -InterfaceIndex $if -AddressFamily IPv4 | Where-Object { $_.IPAddress -notmatch '^169\.254\.' } | Select-Object -First 1
$dns = (Get-DnsClientServerAddress -InterfaceIndex $if -AddressFamily IPv4).ServerAddresses
if (-not $dns) { $dns = @($gw, '8.8.8.8') }

Write-Host ''
Write-Host "  Adapter    : $alias"
Write-Host "  IP address : $($addr.IPAddress)/$($addr.PrefixLength)"
Write-Host "  Gateway    : $gw"
Write-Host "  DNS        : $($dns -join ', ')"
Write-Host "  Now        : $($addr.PrefixOrigin)"
Write-Host ''

if ($addr.PrefixOrigin -ne 'Dhcp') { Done 'Already fixed (manual). Nothing to change.' 'Green' }

if (-not $Yes) {
    $a = Read-Host "Keep this machine on $($addr.IPAddress) permanently? [y/N]"
    if ($a -notmatch '^(y|yes)$') { Done 'Nothing changed.' }
}

$ip = $addr.IPAddress; $len = $addr.PrefixLength
Set-NetIPInterface -InterfaceIndex $if -AddressFamily IPv4 -Dhcp Disabled
Get-NetIPAddress -InterfaceIndex $if -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
Get-NetRoute -InterfaceIndex $if -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
New-NetIPAddress -InterfaceIndex $if -IPAddress $ip -PrefixLength $len -DefaultGateway $gw | Out-Null
Set-DnsClientServerAddress -InterfaceIndex $if -ServerAddresses $dns
Start-Sleep -Seconds 3

$now = Get-NetIPAddress -InterfaceIndex $if -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object IPAddress -eq $ip
if ($now -and $now.PrefixOrigin -eq 'Manual') {
    Done "Locked: $ip (fixed). Reserve this IP on your router too, so it is never handed to another device." 'Green'
} else {
    Done 'The address did not come back as expected. Check with: ipconfig' 'Red'
}
