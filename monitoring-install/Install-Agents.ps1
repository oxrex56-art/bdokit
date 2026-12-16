# =====================================================================
# Install-Agents.ps1 - install or re-point Zabbix agent2 and/or Wazuh agent
# on Windows / Windows Server. English-only output so it reads correctly
# in any console font.
#
# Run as Administrator. One line, works in cmd or PowerShell:
#   powershell -ep bypass -c "iwr -useb https://raw.githubusercontent.com/oxrex56-art/bdokit/main/monitoring-install/Install-Agents.ps1 -OutFile $env:TEMP\Install-Agents.ps1; & $env:TEMP\Install-Agents.ps1"
#
# Only one product:  add -Zabbix or -Wazuh at the end of the one-line command above.
#
# Non-interactive:
#   .\Install-Agents.ps1 -Zabbix -Wazuh -ZabbixServer 10.10.10.129 -WazuhManager 10.10.10.129
#
# Running it again with a new server address updates the existing agents
# (config file + service restart) instead of reinstalling.
# =====================================================================
param(
    [switch]$Zabbix,
    [switch]$Wazuh,
    [string]$ZabbixServer = '',
    [string]$WazuhManager = '',
    [string]$AgentName = $env:COMPUTERNAME,
    [switch]$SkipSignatureCheck
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Versions: agent2 6.4 matches a 6.4 server; the Wazuh agent must not be newer than the manager.
$ZabbixMsiUrl = 'https://cdn.zabbix.com/zabbix/binaries/stable/6.4/6.4.21/zabbix_agent2-6.4.21-windows-amd64-openssl.msi'
$WazuhMsiUrl  = 'https://packages.wazuh.com/4.x/windows/wazuh-agent-4.14.11-1.msi'

$ZabbixConf = 'C:\Program Files\Zabbix Agent 2\zabbix_agent2.conf'
$WazuhConf  = 'C:\Program Files (x86)\ossec-agent\ossec.conf'

$SafeName = '^[A-Za-z0-9._-]+$'
$Here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$LogFile = Join-Path $env:TEMP ("install-agents-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

function Say([string]$m, [string]$c = 'Gray') { Write-Host $m -ForegroundColor $c }
function Step([string]$m) { Write-Host "`n==> $m" -ForegroundColor Cyan }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Read-Safe([string]$prompt, [string]$default = '') {
    while ($true) {
        $suffix = ''
        if ($default) { $suffix = " [$default]" }
        $v = Read-Host "$prompt$suffix"
        if ([string]::IsNullOrWhiteSpace($v)) { $v = $default }
        if ($v -and $v -match $SafeName) { return $v.Trim() }
        Say 'Letters, digits, dot, underscore and dash only. Try again.' 'Yellow'
    }
}

function Test-Port([string]$HostName, [int]$Port) {
    try {
        $c = New-Object Net.Sockets.TcpClient
        $iar = $c.BeginConnect($HostName, $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(3000) -and $c.Connected
        $c.Close()
        return $ok
    } catch { return $false }
}

function Test-ServerName([string]$Name) {
    if ($Name -match '^\d{1,3}(\.\d{1,3}){3}$') { return $true }
    try { [Net.Dns]::GetHostAddresses($Name) | Out-Null; return $true } catch { return $false }
}

# Ask until the server answers on every port (or the user insists)
function Ask-Server([string]$Label, [string]$Current, [string]$Default, [int[]]$Ports) {
    while ($true) {
        if (-not $Current) { $Current = Read-Safe "$Label IP (example 10.10.10.129)" $Default }
        $good = $true
        if (-not (Test-ServerName $Current)) {
            Say "'$Current' is not an IP address and this computer cannot resolve that name." 'Yellow'
            Say "Type the server's IP address instead, for example 10.10.10.129" 'Yellow'
            $good = $false
        } else {
            foreach ($p in $Ports) {
                if (Test-Port $Current $p) { Say "$Label ${Current}:$p reachable" 'Green' }
                else { Say "$Label cannot reach ${Current}:$p" 'Yellow'; $good = $false }
            }
        }
        if ($good) { return $Current }
        $a = Read-Host "Type y to use '$Current' anyway, or press Enter to type it again"
        if ($a -match '^(y|yes)$') { return $Current }
        $Current = ''; $Default = ''
    }
}

function Get-MyIp([string]$Server) {
    try {
        $dst = [Net.Dns]::GetHostAddresses($Server) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
        $ip = (Find-NetRoute -RemoteIPAddress $dst.IPAddressToString -ErrorAction Stop | Where-Object { $_.IPAddress } | Select-Object -First 1).IPAddress
        if ($ip) { return $ip }
    } catch { }
    return (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | Select-Object -First 1).IPAddress
}

# ---------- Zabbix API: add or update this host ----------
$script:ZbxToken = $null
$script:ZbxLegacy = $false
function Invoke-Zbx([string]$Url, [string]$Method, $Params) {
    $body = @{ jsonrpc = '2.0'; method = $Method; params = $Params; id = 1 }
    $headers = @{}
    if ($script:ZbxToken) {
        $headers['Authorization'] = "Bearer $($script:ZbxToken)"
        if ($script:ZbxLegacy) { $body['auth'] = $script:ZbxToken }
    }
    $json = $body | ConvertTo-Json -Depth 10 -Compress
    $r = Invoke-RestMethod -Uri $Url -Method Post -ContentType 'application/json-rpc' -Headers $headers -Body $json -TimeoutSec 20
    if ($r.error) { throw "$Method : $($r.error.data) $($r.error.message)" }
    return $r.result
}

function Register-ZabbixHost([string]$Server, [string]$Pass, [string]$MyIp) {
    Step "Adding '$AgentName' ($MyIp) to Zabbix"
    $url = $null; $ver = $null
    foreach ($u in @("http://$Server/api_jsonrpc.php", "http://$Server/zabbix/api_jsonrpc.php", "http://${Server}:8080/api_jsonrpc.php")) {
        try { $ver = Invoke-Zbx $u 'apiinfo.version' @{}; $url = $u; break } catch { }
    }
    if (-not $url) { Say "Zabbix web/API not reachable at http://$Server/ ; add the host in the web page." 'Yellow'; return }
    $v = "$ver".Split('.'); $mj = [int]$v[0]; $mn = [int]$v[1]
    $script:ZbxLegacy = ($mj -lt 6) -or ($mj -eq 6 -and $mn -lt 4)
    $userKey = if (($mj -gt 5) -or ($mj -eq 5 -and $mn -ge 4)) { 'username' } else { 'user' }
    try { $script:ZbxToken = Invoke-Zbx $url 'user.login' @{ $userKey = 'Admin'; password = $Pass } }
    catch { Say 'Zabbix login failed for Admin (wrong password?). Host not added.' 'Yellow'; return }

    try {
        $iface = @{ type = 1; main = 1; useip = 1; ip = $MyIp; dns = ''; port = '10050' }
        $templates = @('Windows by Zabbix agent active', 'Windows by Zabbix agent')
        $found = @(Invoke-Zbx $url 'host.get' @{ filter = @{ host = @($AgentName) }; output = @('hostid');
                   selectParentTemplates = @('host'); selectInterfaces = @('interfaceid', 'type', 'main', 'ip') })
        if ($found.Count -gt 0 -and $found[0]) {
            $hid = $found[0].hostid
            $main = @($found[0].interfaces | Where-Object { "$($_.type)" -eq '1' -and "$($_.main)" -eq '1' })
            if ($main.Count -gt 0) { Invoke-Zbx $url 'hostinterface.update' @{ interfaceid = $main[0].interfaceid; ip = $MyIp; useip = 1 } | Out-Null }
            else { $iface['hostid'] = $hid; Invoke-Zbx $url 'hostinterface.create' $iface | Out-Null }
            $has = @($found[0].parentTemplates | Where-Object { $_.host -like 'Windows by Zabbix agent*' } | ForEach-Object { $_.host })
            if ($has.Count -eq 0) {
                foreach ($t in $templates) {
                    $tt = @(Invoke-Zbx $url 'template.get' @{ filter = @{ host = @($t) }; output = @('templateid') })
                    if ($tt.Count -gt 0 -and $tt[0]) {
                        Invoke-Zbx $url 'host.massadd' @{ hosts = @(@{ hostid = $hid }); templates = @(@{ templateid = $tt[0].templateid }) } | Out-Null
                        $has = @($t); break
                    }
                }
            }
            Say "Host '$AgentName' already existed in Zabbix: interface set to $MyIp, template $($has -join ', ')" 'Green'
        } else {
            $g = @(Invoke-Zbx $url 'hostgroup.get' @{ filter = @{ name = @('Windows servers') }; output = @('groupid') })
            if ($g.Count -gt 0 -and $g[0]) { $gid = $g[0].groupid }
            else { $gid = @((Invoke-Zbx $url 'hostgroup.create' @{ name = 'Windows servers' }).groupids)[0] }
            $params = @{ host = $AgentName; groups = @(@{ groupid = $gid }); interfaces = @($iface) }
            $tname = '-'
            foreach ($t in $templates) {
                $tt = @(Invoke-Zbx $url 'template.get' @{ filter = @{ host = @($t) }; output = @('templateid') })
                if ($tt.Count -gt 0 -and $tt[0]) { $params['templates'] = @(@{ templateid = $tt[0].templateid }); $tname = $t; break }
            }
            Invoke-Zbx $url 'host.create' $params | Out-Null
            Say "Host '$AgentName' added to Zabbix (group 'Windows servers', template '$tname', IP $MyIp)" 'Green'
        }
    } catch {
        Say "Could not add the host automatically: $($_.Exception.Message)" 'Yellow'
    } finally {
        try { Invoke-Zbx $url 'user.logout' @() | Out-Null } catch { }
        $script:ZbxToken = $null
    }
}

function Get-Msi([string]$Url, [string]$Pattern) {
    foreach ($dir in @($Here, (Join-Path $env:USERPROFILE 'Downloads'))) {
        $f = Get-ChildItem -Path $dir -Filter $Pattern -File -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($f) { Say "Using existing file: $($f.FullName)"; return $f.FullName }
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $out = Join-Path $env:TEMP ([IO.Path]::GetFileName($Url))
    Say "Downloading $Url"
    Invoke-WebRequest -Uri $Url -OutFile $out -UseBasicParsing
    return $out
}

function Confirm-Signature([string]$Msi) {
    $sig = Get-AuthenticodeSignature -FilePath $Msi
    if ($sig.Status -eq 'Valid') { Say "Signature OK: $($sig.SignerCertificate.Subject)" 'Green'; return }
    $msg = "Signature check failed for $([IO.Path]::GetFileName($Msi)) (status: $($sig.Status))"
    if ($SkipSignatureCheck) { Say "$msg - skipped (-SkipSignatureCheck)" 'Yellow'; return }
    throw "$msg. If you trust the file, run again with -SkipSignatureCheck"
}

function Invoke-Msi([string]$Msi, [string]$Props, [string]$Tag) {
    $msiLog = Join-Path $env:TEMP "$Tag-msi.log"
    $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList "/i `"$Msi`" $Props /l*v `"$msiLog`"" -Wait -PassThru
    switch ($p.ExitCode) {
        0       { return }
        3010    { Say 'Installed (a reboot is needed for some parts)' 'Yellow'; return }
        1638    { Say 'Another version is already installed; keeping it and updating its settings' 'Yellow'; return }
        default { throw "msiexec failed (exit $($p.ExitCode)). Log: $msiLog" }
    }
}

function Wait-Service([string]$Name) {
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) { throw "Service '$Name' not found" }
    if ($svc.Status -ne 'Running') { Start-Service -Name $Name }
    for ($i = 0; $i -lt 15; $i++) {
        if ((Get-Service -Name $Name).Status -eq 'Running') { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false)))
}

function Set-ZabbixConfig([string]$Server) {
    if (-not (Test-Path $ZabbixConf)) { throw "Config not found: $ZabbixConf" }
    Copy-Item $ZabbixConf "$ZabbixConf.bak" -Force
    $lines = [IO.File]::ReadAllLines($ZabbixConf)
    # HostMetadata=Windows lets the Zabbix server add this host by itself (see setup-autoreg.sh)
    $want = [ordered]@{ Server = $Server; ServerActive = $Server; Hostname = $AgentName; HostMetadata = 'Windows' }
    $seen = @{}
    $out = foreach ($l in $lines) {
        $hit = $null
        foreach ($k in $want.Keys) { if ($l -match "^$k=") { $hit = $k; break } }
        if ($hit) { $seen[$hit] = $true; "$hit=$($want[$hit])" } else { $l }
    }
    foreach ($k in $want.Keys) { if (-not $seen[$k]) { $out += "$k=$($want[$k])" } }
    Write-Utf8NoBom $ZabbixConf (($out -join "`r`n") + "`r`n")
}

function Set-WazuhConfig([string]$Manager) {
    if (-not (Test-Path $WazuhConf)) { throw "Config not found: $WazuhConf" }
    Copy-Item $WazuhConf "$WazuhConf.bak" -Force
    $t = [IO.File]::ReadAllText($WazuhConf)
    $t = [regex]::Replace($t, '<address>[^<]*</address>', "<address>$Manager</address>")
    Write-Utf8NoBom $WazuhConf $t
}

function Install-ZabbixAgent2([string]$Server) {
    Step "Zabbix agent2  (server = $Server, hostname = $AgentName)"
    if (Get-Service -Name 'Zabbix Agent 2' -ErrorAction SilentlyContinue) {
        Say 'Zabbix Agent 2 is already installed; updating its settings'
    } else {
        $msi = Get-Msi $ZabbixMsiUrl 'zabbix_agent2-6.4*-windows-amd64-openssl.msi'
        Confirm-Signature $msi
        Invoke-Msi $msi "/qn SERVER=$Server SERVERACTIVE=$Server HOSTNAME=$AgentName HOSTMETADATA=Windows" 'zabbix-agent2'
    }
    Set-ZabbixConfig $Server

    $rule = Get-NetFirewallRule -DisplayName 'Zabbix Agent 10050' -ErrorAction SilentlyContinue
    if ($rule) { $rule | Remove-NetFirewallRule }
    $fw = @{ DisplayName = 'Zabbix Agent 10050'; Direction = 'Inbound'; Protocol = 'TCP'; LocalPort = 10050; Action = 'Allow' }
    if ($Server -match '^\d{1,3}(\.\d{1,3}){3}$') { $fw.RemoteAddress = $Server }
    New-NetFirewallRule @fw | Out-Null
    Say "Firewall: port 10050 allowed from $Server"

    Restart-Service -Name 'Zabbix Agent 2' -ErrorAction SilentlyContinue
    if (Wait-Service 'Zabbix Agent 2') { Say 'Zabbix Agent 2: Running' 'Green' }
    else { throw 'Zabbix Agent 2 is not running. See the log in C:\Program Files\Zabbix Agent 2\' }
}

function Install-WazuhAgent([string]$Manager) {
    Step "Wazuh agent  (manager = $Manager, name = $AgentName)"
    if (Get-Service -Name 'WazuhSvc' -ErrorAction SilentlyContinue) {
        Say 'Wazuh agent is already installed; updating its settings'
    } else {
        $msi = Get-Msi $WazuhMsiUrl 'wazuh-agent-*.msi'
        Confirm-Signature $msi
        Invoke-Msi $msi "/q WAZUH_MANAGER=`"$Manager`" WAZUH_REGISTRATION_SERVER=`"$Manager`" WAZUH_AGENT_NAME=`"$AgentName`"" 'wazuh-agent'
    }
    Set-WazuhConfig $Manager
    Restart-Service -Name 'WazuhSvc' -ErrorAction SilentlyContinue
    if (Wait-Service 'WazuhSvc') { Say 'WazuhSvc: Running' 'Green' }
    else { throw 'WazuhSvc is not running. See C:\Program Files (x86)\ossec-agent\ossec.log' }
    # Wait for enrollment + connection to the manager (normally a few seconds)
    $log = 'C:\Program Files (x86)\ossec-agent\ossec.log'
    $connected = $false
    for ($i = 0; $i -lt 30; $i++) {
        if ((Test-Path $log) -and (Get-Content $log -Tail 50 -ErrorAction SilentlyContinue | Select-String -SimpleMatch 'Connected to the server')) { $connected = $true; break }
        Start-Sleep -Seconds 2
    }
    if ($connected) { Say "Wazuh agent connected to the manager $Manager" 'Green' }
    else { Say "Not connected yet. Check the end of $log" 'Yellow' }
}

# =====================================================================
Start-Transcript -Path $LogFile | Out-Null
$failed = $false
try {
    if (-not (Test-Admin)) { throw 'Run this as Administrator (right-click cmd or PowerShell > Run as administrator).' }

    $os = (Get-CimInstance Win32_OperatingSystem).Caption
    Say "System: $os  |  Agent name: $AgentName"
    if ($AgentName -notmatch $SafeName) { throw "Computer name '$AgentName' has unsupported characters. Use -AgentName." }
    if ($ZabbixServer -and $ZabbixServer -notmatch $SafeName) { throw 'ZabbixServer has unsupported characters' }
    if ($WazuhManager -and $WazuhManager -notmatch $SafeName) { throw 'WazuhManager has unsupported characters' }

    if (-not ($Zabbix -or $Wazuh)) {
        Write-Host "`nWhat do you want to install or update?"
        Write-Host '  1) Zabbix agent2'
        Write-Host '  2) Wazuh agent'
        Write-Host '  3) Both'
        switch (Read-Host 'Type 1, 2 or 3') {
            '1' { $Zabbix = $true }
            '2' { $Wazuh = $true }
            '3' { $Zabbix = $true; $Wazuh = $true }
            default { throw 'No valid choice' }
        }
    }
    $zbxPass = ''
    if ($Zabbix) {
        Step 'Zabbix server'
        $ZabbixServer = Ask-Server 'Zabbix server' $ZabbixServer '' @(10051)
        if ($ZabbixServer -notmatch $SafeName) { throw 'ZabbixServer has unsupported characters' }
        $sec = Read-Host 'Zabbix web password for user Admin, to add this host automatically (Enter = skip)' -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $zbxPass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    if ($Wazuh) {
        Step 'Wazuh manager'
        $WazuhManager = Ask-Server 'Wazuh manager' $WazuhManager $ZabbixServer @(1514, 1515)
        if ($WazuhManager -notmatch $SafeName) { throw 'WazuhManager has unsupported characters' }
    }

    $myIp = Get-MyIp $(if ($ZabbixServer) { $ZabbixServer } else { $WazuhManager })
    if ($Zabbix) {
        Install-ZabbixAgent2 $ZabbixServer
        if ($zbxPass) { Register-ZabbixHost $ZabbixServer $zbxPass $myIp }
        else { Say 'Skipped adding the host through the API (no Admin password given).' }
        $zbxPass = $null
    }
    if ($Wazuh)  { Install-WazuhAgent  $WazuhManager }

    Step 'Next'
    if ($Zabbix) { Say "Zabbix: open Monitoring > Hosts and look for '$AgentName' (IP $myIp). The ZBX icon turns green within 1-2 minutes." }
    if ($Wazuh)  { Say "Wazuh : Agents page should show '$AgentName' as Active within a minute" }
    Say "`nDone" 'Green'
} catch {
    $failed = $true
    Say "`nError: $($_.Exception.Message)" 'Red'
} finally {
    Say "Log: $LogFile"
    Stop-Transcript | Out-Null
}
if ($Host.Name -eq 'ConsoleHost') { Read-Host "`nPress Enter to close" | Out-Null }
if ($failed) { exit 1 }
