# =====================================================================
# Install-Agents.ps1 - install, upgrade or re-point Zabbix agent2 (8.0)
# and/or Wazuh agent (4.14) on Windows / Windows Server, then add the
# machine to Zabbix through its API. Every question comes with a short
# explanation of what to type (Thai in Windows Terminal, English in the
# classic console, which cannot draw Thai letters).
#
# Run as Administrator. One line, works in cmd or PowerShell:
#   powershell -ep bypass -c "iwr -useb https://raw.githubusercontent.com/oxrex56-art/bdokit/main/monitoring-install/Install-Agents.ps1 -OutFile $env:TEMP\Install-Agents.ps1; & $env:TEMP\Install-Agents.ps1"
#
# Only one product:  add -Zabbix or -Wazuh at the end of the one-line command above.
# Quick:             add -Quick   (asks only for the server IP, installs the agents that server needs)
# Pick everything:   add -Choose
# Language:          add -Thai or -English to force one.
#
# Non-interactive:
#   .\Install-Agents.ps1 -Zabbix -Wazuh -ZabbixServer 10.10.10.129 -WazuhManager 10.10.10.129
#
# Running it again with a new server address updates the existing agents
# (config file + service restart). An older Zabbix agent2 is upgraded.
# =====================================================================
param(
    [switch]$Quick,
    [switch]$Choose,
    [switch]$Zabbix,
    [switch]$Wazuh,
    [string]$ZabbixServer = '',
    [string]$WazuhManager = '',
    [string]$AgentName = $env:COMPUTERNAME,
    [switch]$SkipSignatureCheck,
    [switch]$Thai,
    [switch]$English
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Versions: the agent must not be newer than its server.
$ZabbixVersion = '8.0'
$ZabbixMsi = @{
    '8.0' = 'https://cdn.zabbix.com/zabbix/binaries/stable/8.0/8.0.0/zabbix_agent2-8.0.0-windows-amd64-openssl.msi'
    '6.4' = 'https://cdn.zabbix.com/zabbix/binaries/stable/6.4/6.4.21/zabbix_agent2-6.4.21-windows-amd64-openssl.msi'
}
$WazuhMsiUrl  = 'https://packages.wazuh.com/4.x/windows/wazuh-agent-4.14.11-1.msi'

$ZabbixConf = 'C:\Program Files\Zabbix Agent 2\zabbix_agent2.conf'
$WazuhConf  = 'C:\Program Files (x86)\ossec-agent\ossec.conf'

$SafeName = '^[A-Za-z0-9._-]+$'
$Here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$LogFile = Join-Path $env:TEMP ("install-agents-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

# Thai only where the screen can draw it (Windows Terminal); the classic console shows boxes
$UseThai = if ($English) { $false } elseif ($Thai) { $true } else { [bool]$env:WT_SESSION }
if ($UseThai) { try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { } }
function T([string]$en, [string]$th) { if ($UseThai) { $th } else { $en } }

function Say([string]$m, [string]$c = 'Gray') { Write-Host $m -ForegroundColor $c }
function Step([string]$m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Explain([string]$en, [string]$th) {
    Write-Host ''
    Write-Host ('  +- ' + (T 'What to type' 'ต้องใส่อะไร')) -ForegroundColor Yellow
    foreach ($l in ((T $en $th) -split "`n")) { Write-Host ('  | ' + $l.TrimEnd("`r")) -ForegroundColor Yellow }
    Write-Host '  +-' -ForegroundColor Yellow
}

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
        Say (T 'Letters, digits, dot, underscore and dash only. Try again.' 'ใช้ได้เฉพาะตัวอังกฤษ ตัวเลข . _ - ลองใหม่') 'Yellow'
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

$OwnIps = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | ForEach-Object { $_.IPAddress })

# Ask until the server answers on every port (or the user insists)
function Ask-Server([string]$Label, [string]$Current, [string]$Default, [int[]]$Ports) {
    while ($true) {
        if (-not $Current) { $Current = Read-Safe "$Label IP" $Default }
        $good = $true
        if (-not (Test-ServerName $Current)) {
            Say (T "'$Current' is not an IP address and this computer cannot resolve that name. Type the server's IP, for example 10.10.10.129" "'$Current' ไม่ใช่ IP และเครื่องนี้หาชื่อนี้ไม่เจอ (ชื่อเว็บอย่าง myHR ใช้ไม่ได้) ให้ใส่เป็นตัวเลข IP เช่น 10.10.10.129") 'Yellow'
            $good = $false
        } else {
            foreach ($p in $Ports) {
                if (Test-Port $Current $p) { Say (T "$Label ${Current}:$p reachable" "$Label ต่อ ${Current}:$p ได้") 'Green' }
                else { Say (T "$Label cannot reach ${Current}:$p" "$Label ต่อ ${Current}:$p ไม่ได้") 'Yellow'; $good = $false }
            }
            if (-not $good) {
                if ($OwnIps -contains $Current) { Say (T "$Current is THIS computer's own IP. Type the IP of the server machine instead." "$Current คือ IP ของเครื่องนี้เอง ต้องใส่ IP ของเครื่อง server แทน") 'Yellow' }
                else { Say (T "Check: the server is on, the IP is right, and its firewall allows port(s) $($Ports -join ', ')" "ตรวจว่า: เครื่อง server เปิดอยู่, IP ถูก, และ firewall ของ server เปิดพอร์ต $($Ports -join ', ') แล้ว") 'Yellow' }
            }
        }
        if ($good) { return $Current }
        $a = Read-Host (T "Press Enter to type the IP again, or type y to keep '$Current' anyway" "กด Enter เพื่อพิมพ์ IP ใหม่ หรือพิมพ์ y เพื่อใช้ '$Current' ต่อไปเลย")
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
    return ($OwnIps | Select-Object -First 1)
}

function Read-AdminPass {
    $__en = @"
Zabbix Admin password: the password you use to log in to the Zabbix web page
(http://$ZabbixServer/) with the user name Admin.
- Not this computer's Windows password, and not the database password.
- If nobody changed it yet, it is: zabbix
- Used once to add this computer to Zabbix; it is not saved.
- You see * while typing; that is normal.
- Just press Enter to skip (then add the host yourself in the web page).
"@
    $__th = @"
รหัสผ่าน Admin ของ Zabbix: คือรหัสที่ใช้ล็อกอินหน้าเว็บ Zabbix
(http://$ZabbixServer/) ด้วยชื่อผู้ใช้ Admin
- ไม่ใช่รหัส Windows ของเครื่องนี้ และไม่ใช่รหัสฐานข้อมูล
- ถ้ายังไม่เคยเปลี่ยน รหัสคือ zabbix
- ใช้ครั้งเดียวเพื่อเพิ่มเครื่องนี้เข้า Zabbix และไม่บันทึกเก็บไว้
- ตอนพิมพ์จะขึ้นเป็น * เป็นเรื่องปกติ
- กด Enter เฉยๆ เพื่อข้าม (แล้วต้องไปเพิ่ม host เองในหน้าเว็บ)
"@
    Explain $__en $__th
    $sec = Read-Host (T 'Zabbix Admin password' 'รหัสผ่าน Admin ของ Zabbix') -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

# ---------- Zabbix API ----------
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

function Find-ZbxApi([string]$Server) {
    foreach ($u in @("http://$Server/api_jsonrpc.php", "http://$Server/zabbix/api_jsonrpc.php", "http://${Server}:8080/api_jsonrpc.php")) {
        try { $v = Invoke-Zbx $u 'apiinfo.version' @{}; return @{ Url = $u; Version = "$v" } } catch { }
    }
    return $null
}

# Returns 'ok', 'badpass' or 'fail'
function Register-ZabbixHost([string]$Server, [string]$Pass, [string]$MyIp) {
    Step (T "Adding '$AgentName' ($MyIp) to Zabbix" "เพิ่ม '$AgentName' ($MyIp) เข้า Zabbix")
    $api = Find-ZbxApi $Server
    if (-not $api) { Say (T "Zabbix web/API not reachable at http://$Server/ ; add the host in the web page." "ต่อหน้าเว็บ/API ของ Zabbix ที่ http://$Server/ ไม่ได้ ให้เพิ่ม host เองในหน้าเว็บ") 'Yellow'; return 'fail' }
    $url = $api.Url
    $v = $api.Version.Split('.'); $mj = [int]$v[0]; $mn = [int]$v[1]
    $script:ZbxLegacy = ($mj -lt 6) -or ($mj -eq 6 -and $mn -lt 4)
    $userKey = if (($mj -gt 5) -or ($mj -eq 5 -and $mn -ge 4)) { 'username' } else { 'user' }
    try { $script:ZbxToken = Invoke-Zbx $url 'user.login' @{ $userKey = 'Admin'; password = $Pass } }
    catch { return 'badpass' }

    try {
        $iface = @{ type = 1; main = 1; useip = 1; ip = $MyIp; dns = ''; port = '10050' }
        $templates = @('Windows by Zabbix agent active', 'Windows by Zabbix agent')
        $found = @(Invoke-Zbx $url 'host.get' @{ filter = @{ host = @($AgentName) }; output = @('hostid');
                   selectParentTemplates = @('host'); selectInterfaces = 'extend' })
        if ($found.Count -gt 0 -and $found[0]) {
            $hid = $found[0].hostid
            # host.update with the full interface list works on 6.x, 7.x and 8.0
            # (hostinterface.update/create were removed in 8.0)
            $ifs = @(); $done = $false
            foreach ($i in @($found[0].interfaces)) {
                $n = @{ interfaceid = $i.interfaceid; type = $i.type; main = $i.main; useip = $i.useip; ip = $i.ip; dns = $i.dns; port = $i.port }
                if ("$($i.type)" -eq '2' -and $i.details -and $i.details.PSObject.Properties.Count -gt 0) { $n['details'] = $i.details }
                if (-not $done -and "$($i.type)" -eq '1' -and "$($i.main)" -eq '1') { $n['ip'] = $MyIp; $n['useip'] = 1; $done = $true }
                $ifs += $n
            }
            if (-not $done) { $ifs += $iface }
            Invoke-Zbx $url 'host.update' @{ hostid = $hid; interfaces = $ifs } | Out-Null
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
            Say (T "Host '$AgentName' was already in Zabbix: IP set to $MyIp, template $($has -join ', ')" "มี host '$AgentName' ใน Zabbix อยู่แล้ว: ตั้ง IP เป็น $MyIp, template $($has -join ', ')") 'Green'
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
            Say (T "Host '$AgentName' added to Zabbix (group 'Windows servers', template '$tname', IP $MyIp)" "เพิ่ม host '$AgentName' เข้า Zabbix แล้ว (กลุ่ม 'Windows servers', template '$tname', IP $MyIp)") 'Green'
        }
        return 'ok'
    } catch {
        Say "$($_.Exception.Message)" 'Yellow'
        return 'fail'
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

# Installed Zabbix agent2 (uninstall entry), or $null
function Get-ZabbixAgent2Product {
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    Get-ItemProperty $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -like 'Zabbix Agent 2*' -and $_.DisplayName -notlike '*plugin*' } | Select-Object -First 1
}

function Install-ZabbixAgent2([string]$Server) {
    Step (T "Zabbix agent2 $ZabbixVersion  (server = $Server, hostname = $AgentName)" "Zabbix agent2 $ZabbixVersion  (server = $Server, ชื่อ = $AgentName)")
    $prod = Get-ZabbixAgent2Product
    $have = if ($prod) { "$($prod.DisplayVersion)" } else { '' }
    $haveMM = if ($have) { ($have.Split('.')[0..1] -join '.') } else { '' }
    if ($have -and $haveMM -ne $ZabbixVersion) {
        Say (T "Zabbix agent2 $have is installed; replacing it with $ZabbixVersion (settings are written again)" "มี Zabbix agent2 $have อยู่ จะเปลี่ยนเป็น $ZabbixVersion (ค่าตั้งจะถูกเขียนใหม่ให้)") 'Yellow'
        if (Test-Path $ZabbixConf) { Copy-Item $ZabbixConf (Join-Path $env:TEMP 'zabbix_agent2.conf.before-upgrade') -Force }
        Stop-Service -Name 'Zabbix Agent 2' -ErrorAction SilentlyContinue
        $p = Start-Process msiexec.exe -ArgumentList "/x $($prod.PSChildName) /qn /l*v `"$env:TEMP\zabbix-agent2-uninstall.log`"" -Wait -PassThru
        if ($p.ExitCode -notin 0, 3010) { throw "Could not remove Zabbix agent2 $have (exit $($p.ExitCode))" }
        $have = ''
    }
    if ($have) {
        Say (T "Zabbix agent2 $have is already installed; updating its settings" "มี Zabbix agent2 $have อยู่แล้ว ปรับค่าตั้งให้ใหม่")
    } else {
        $msi = Get-Msi $ZabbixMsi[$ZabbixVersion] "zabbix_agent2-$ZabbixVersion*-windows-amd64-openssl.msi"
        Confirm-Signature $msi
        Invoke-Msi $msi "/qn SERVER=$Server SERVERACTIVE=$Server HOSTNAME=$AgentName HOSTMETADATA=Windows" 'zabbix-agent2'
    }
    Set-ZabbixConfig $Server

    $rule = Get-NetFirewallRule -DisplayName 'Zabbix Agent 10050' -ErrorAction SilentlyContinue
    if ($rule) { $rule | Remove-NetFirewallRule }
    $fw = @{ DisplayName = 'Zabbix Agent 10050'; Direction = 'Inbound'; Protocol = 'TCP'; LocalPort = 10050; Action = 'Allow' }
    if ($Server -match '^\d{1,3}(\.\d{1,3}){3}$') { $fw.RemoteAddress = $Server }
    New-NetFirewallRule @fw | Out-Null
    Say (T "Firewall: port 10050 allowed from $Server" "Firewall: เปิดพอร์ต 10050 ให้ $Server แล้ว")

    Restart-Service -Name 'Zabbix Agent 2' -ErrorAction SilentlyContinue
    if (Wait-Service 'Zabbix Agent 2') { Say 'Zabbix Agent 2: Running' 'Green' }
    else { throw 'Zabbix Agent 2 is not running. See the log in C:\Program Files\Zabbix Agent 2\' }
}

function Install-WazuhAgent([string]$Manager) {
    Step "Wazuh agent  (manager = $Manager, name = $AgentName)"
    if (Get-Service -Name 'WazuhSvc' -ErrorAction SilentlyContinue) {
        Say (T 'Wazuh agent is already installed; updating its settings' 'มี Wazuh agent อยู่แล้ว ปรับค่าตั้งให้ใหม่')
    } else {
        $msi = Get-Msi $WazuhMsiUrl 'wazuh-agent-*.msi'
        Confirm-Signature $msi
        Invoke-Msi $msi "/q WAZUH_MANAGER=`"$Manager`" WAZUH_REGISTRATION_SERVER=`"$Manager`" WAZUH_AGENT_NAME=`"$AgentName`"" 'wazuh-agent'
    }
    Set-WazuhConfig $Manager
    Restart-Service -Name 'WazuhSvc' -ErrorAction SilentlyContinue
    if (Wait-Service 'WazuhSvc') { Say 'WazuhSvc: Running' 'Green' }
    else { throw 'WazuhSvc is not running. See C:\Program Files (x86)\ossec-agent\ossec.log' }
    $log = 'C:\Program Files (x86)\ossec-agent\ossec.log'
    $connected = $false
    for ($i = 0; $i -lt 30; $i++) {
        if ((Test-Path $log) -and (Get-Content $log -Tail 50 -ErrorAction SilentlyContinue | Select-String -SimpleMatch 'Connected to the server')) { $connected = $true; break }
        Start-Sleep -Seconds 2
    }
    if ($connected) { Say (T "Wazuh agent connected to the manager $Manager" "Wazuh agent ต่อกับ server $Manager แล้ว") 'Green' }
    else { Say (T "Not connected yet. Check the end of $log" "ยังต่อไม่ติด ดูท้ายไฟล์ $log") 'Yellow' }
}

# =====================================================================
Start-Transcript -Path $LogFile | Out-Null
$failed = $false
try {
    if (-not (Test-Admin)) { throw (T 'Run this as Administrator (right-click cmd or PowerShell > Run as administrator).' 'ต้องรันแบบ Administrator (คลิกขวา cmd หรือ PowerShell > Run as administrator)') }

    $os = (Get-CimInstance Win32_OperatingSystem).Caption
    Say "System: $os  |  IP: $($OwnIps -join ', ')"
    if ($ZabbixServer -and $ZabbixServer -notmatch $SafeName) { throw 'ZabbixServer has unsupported characters' }
    if ($WazuhManager -and $WazuhManager -notmatch $SafeName) { throw 'WazuhManager has unsupported characters' }

    if ($Zabbix -or $Wazuh) { $Quick = $false }
    elseif (-not $Quick -and -not $Choose) {
        $__en = @"
1 = Quick (recommended): asks only for the server IP, then installs by itself.
    It looks at what runs on that server and installs the matching agents.
2 = Choose: pick Zabbix or Wazuh, the agent name and each server yourself.
Type 1 or 2, or just press Enter for 1.
"@
        $__th = @"
1 = แบบสั้น (แนะนำ): ถามแค่ IP ของ server แล้วลงให้เอง
    สคริปต์ดูเองว่า server นั้นมี Zabbix หรือ Wazuh แล้วลง agent ให้ตรงกัน
2 = เลือกเอง: เลือก Zabbix หรือ Wazuh ตั้งชื่อ และใส่ server แยกกันได้
พิมพ์ 1 หรือ 2 หรือกด Enter เฉยๆ เพื่อใช้แบบ 1
"@
        Explain $__en $__th
        $a = Read-Host (T 'Install type [1]' 'แบบติดตั้ง [1]')
        if ($a -ne '2') { $Quick = $true }
    }

    if ($Quick) {
        $srv = if ($ZabbixServer) { $ZabbixServer } else { $WazuhManager }
        if (-not $srv) {
            $__en = @"
Server IP: the number you type in the browser to open the Zabbix or Wazuh web page,
for example 10.10.10.129   (on the server, hostname -I shows it)
Not the site name, and not this computer's own IP ($($OwnIps -join ', ')).
"@
            $__th = @"
IP ของ server: เลขที่พิมพ์ในเบราว์เซอร์เพื่อเปิดหน้าเว็บ Zabbix หรือ Wazuh
เช่น 10.10.10.129   (ดูที่เครื่อง server ด้วยคำสั่ง hostname -I)
ห้ามใส่ชื่อเว็บ และห้ามใส่ IP ของเครื่องนี้เอง ($($OwnIps -join ', '))
"@
            Explain $__en $__th
        }
        while ($true) {
            if (-not $srv) { $srv = Read-Safe (T 'Server IP' 'IP ของ server') }
            $hasZ = Test-Port $srv 10051
            $hasW = (Test-Port $srv 1514) -and (Test-Port $srv 1515)
            if ($hasZ -or $hasW) { break }
            if ($OwnIps -contains $srv) { Say (T "$srv is THIS computer's own IP. Type the IP of the server machine instead." "$srv คือ IP ของเครื่องนี้เอง ต้องใส่ IP ของเครื่อง server แทน") 'Yellow' }
            else { Say (T "No Zabbix (10051) or Wazuh (1514, 1515) answers at $srv. Check the IP, that the server is on, and its firewall." "ที่ $srv ไม่มี Zabbix (10051) หรือ Wazuh (1514, 1515) ตอบกลับ ตรวจเลข IP, ว่าเครื่อง server เปิดอยู่ และ firewall ของ server") 'Yellow' }
            $srv = ''
        }
        if ($hasZ) { $Zabbix = $true; $ZabbixServer = $srv }
        if ($hasW) { $Wazuh = $true; $WazuhManager = $srv }
        $foundNames = @(); if ($hasZ) { $foundNames += 'Zabbix' }; if ($hasW) { $foundNames += 'Wazuh' }
        Say (T "Found on ${srv}: $($foundNames -join ', ')" "ที่ $srv พบ: $($foundNames -join ', ')") 'Green'
    }

    if (-not ($Zabbix -or $Wazuh)) {
        $__en = @"
Choose what to install on THIS computer:
  1 = Zabbix agent2 $ZabbixVersion  (sends CPU, RAM, disk, network data to the Zabbix server)
  2 = Wazuh agent 4.14   (sends security logs to the Wazuh server)
  3 = Both (most common)
Type the number and press Enter.
"@
        $__th = @"
เลือกว่าจะติดตั้งอะไรบนเครื่องนี้:
  1 = Zabbix agent2 $ZabbixVersion  (ส่งข้อมูล CPU, RAM, ดิสก์, เครือข่าย ไปที่ Zabbix server)
  2 = Wazuh agent 4.14   (ส่ง log ด้านความปลอดภัยไปที่ Wazuh server)
  3 = ทั้งสองอย่าง (ใช้บ่อยสุด)
พิมพ์ตัวเลขแล้วกด Enter
"@
        Explain $__en $__th
        switch (Read-Host (T 'Type 1, 2 or 3' 'เลือก 1, 2 หรือ 3')) {
            '1' { $Zabbix = $true }
            '2' { $Wazuh = $true }
            '3' { $Zabbix = $true; $Wazuh = $true }
            default { throw (T 'No valid choice' 'เลือกไม่ถูกต้อง') }
        }
        $__en = @"
Agent name: the name this computer will have in Zabbix and Wazuh.
- Press Enter to use the name in brackets (this computer's name).
- Or type another name: English letters, digits, . _ - only, no spaces.
- Use a different name for every computer.
"@
        $__th = @"
ชื่อ agent: ชื่อที่จะแสดงในหน้า Zabbix และ Wazuh สำหรับเครื่องนี้
- กด Enter เพื่อใช้ชื่อในวงเล็บ (ชื่อเครื่องนี้)
- หรือพิมพ์ชื่อใหม่: ตัวอังกฤษ ตัวเลข . _ - เท่านั้น ห้ามเว้นวรรค
- แต่ละเครื่องต้องใช้ชื่อไม่ซ้ำกัน
"@
        Explain $__en $__th
        $def = if ($AgentName -match $SafeName) { $AgentName } else { '' }
        $AgentName = Read-Safe (T 'Agent name' 'ชื่อ agent') $def
    }
    if ($AgentName -notmatch $SafeName) { throw "Computer name '$AgentName' has unsupported characters. Use -AgentName." }

    $zbxPass = ''
    if ($Zabbix) {
        Step 'Zabbix server'
        if (-not $ZabbixServer) {
            $__en = @"
Zabbix server IP: the IP address of the machine where the Zabbix SERVER is installed.
- It is the same number you type in the browser to open the Zabbix web page,
  for example 10.10.10.129
- Not sure? On the Zabbix server machine type:  hostname -I
- Numbers only. Do not type the site name (like myHR) or http://
- Do not type this computer's own IP ($($OwnIps -join ', '))
"@
            $__th = @"
Zabbix server IP: เลข IP ของเครื่องที่ติดตั้ง Zabbix SERVER ไว้
- คือเลขเดียวกับที่พิมพ์ในเบราว์เซอร์เพื่อเปิดหน้าเว็บ Zabbix เช่น 10.10.10.129
- ไม่แน่ใจ ให้ไปพิมพ์ที่เครื่อง Zabbix server ว่า:  hostname -I
- ใส่เป็นตัวเลขเท่านั้น ห้ามใส่ชื่อเว็บ (เช่น myHR) หรือ http://
- ห้ามใส่ IP ของเครื่องนี้เอง ($($OwnIps -join ', '))
"@
            Explain $__en $__th
        }
        $ZabbixServer = Ask-Server 'Zabbix server' $ZabbixServer '' @(10051)
        if ($ZabbixServer -notmatch $SafeName) { throw 'ZabbixServer has unsupported characters' }

        # Match the agent to the server version (an agent newer than the server is not supported)
        $api = Find-ZbxApi $ZabbixServer
        if ($api) {
            $svMM = ($api.Version.Split('.')[0..1] -join '.')
            Say (T "Zabbix server version $($api.Version)" "Zabbix server เป็นเวอร์ชัน $($api.Version)") 'Green'
            if ([version]$svMM -lt [version]$ZabbixVersion) {
                if ($Quick -and $ZabbixMsi.ContainsKey($svMM)) {
                    $ZabbixVersion = $svMM
                } elseif ($ZabbixMsi.ContainsKey($svMM)) {
                    $__en = @"
The Zabbix server is version $($api.Version), older than this agent ($ZabbixVersion).
An agent newer than its server is not supported.
- Press Enter = install agent $svMM, to match the server (safe choice).
- Type $ZabbixVersion = install agent $ZabbixVersion anyway.
Better: upgrade the server first by running install-zabbix.sh on it (it keeps all data),
then run this command again on each computer.
"@
                    $__th = @"
Zabbix server เป็นเวอร์ชัน $($api.Version) ซึ่งเก่ากว่า agent ตัวนี้ ($ZabbixVersion)
agent ที่ใหม่กว่า server ไม่รองรับอย่างเป็นทางการ
- กด Enter = ลง agent $svMM ให้ตรงกับ server (ปลอดภัย)
- พิมพ์ $ZabbixVersion = ลง agent $ZabbixVersion ไปเลย
ทางที่ดีที่สุด: อัปเกรด server ก่อน โดยรัน install-zabbix.sh บนเครื่อง server (ข้อมูลเดิมอยู่ครบ)
แล้วค่อยรันคำสั่งนี้ซ้ำบนแต่ละเครื่อง
"@
                    Explain $__en $__th
                    $a = Read-Host (T "Agent version [$svMM]" "เวอร์ชัน agent [$svMM]")
                    if ($a -ne $ZabbixVersion) { $ZabbixVersion = $svMM }
                } else {
                    Say (T "Server $($api.Version) is older than agent $ZabbixVersion. Upgrade the server with install-zabbix.sh if the host stays grey." "server $($api.Version) เก่ากว่า agent $ZabbixVersion ถ้า host ไม่ขึ้นสีเขียว ให้อัปเกรด server ด้วย install-zabbix.sh") 'Yellow'
                }
                Say (T "Agent version: $ZabbixVersion" "จะลง agent เวอร์ชัน $ZabbixVersion") 'Green'
            }
        }
        if (-not $Quick) { $zbxPass = Read-AdminPass }
    }
    if ($Wazuh) {
        Step 'Wazuh manager'
        if (-not $WazuhManager) {
            $__en = @"
Wazuh manager IP: the IP address of the machine where the Wazuh SERVER is installed
(the address you open in the browser as https://<IP>/ for the Wazuh dashboard).
- If Zabbix and Wazuh are on the same server, just press Enter to use the IP in brackets.
- Numbers only, for example 10.10.10.129. Not this computer's own IP.
"@
            $__th = @"
Wazuh manager IP: เลข IP ของเครื่องที่ติดตั้ง Wazuh SERVER ไว้
(คือเลขที่ใช้เปิดหน้าเว็บ Wazuh แบบ https://<IP>/)
- ถ้า Zabbix กับ Wazuh อยู่เครื่องเดียวกัน กด Enter เพื่อใช้ IP ในวงเล็บได้เลย
- ใส่ตัวเลขเท่านั้น เช่น 10.10.10.129 ห้ามใส่ IP ของเครื่องนี้เอง
"@
            Explain $__en $__th
        }
        $WazuhManager = Ask-Server 'Wazuh manager' $WazuhManager $ZabbixServer @(1514, 1515)
        if ($WazuhManager -notmatch $SafeName) { throw 'WazuhManager has unsupported characters' }
    }

    Step (T 'Installing now, no more questions (unless a password was wrong)' 'เริ่มติดตั้ง ไม่มีคำถามเพิ่ม (ยกเว้นใส่รหัสผิด)')
    $myIp = Get-MyIp $(if ($ZabbixServer) { $ZabbixServer } else { $WazuhManager })
    if ($Zabbix) {
        Install-ZabbixAgent2 $ZabbixServer
        $tries = 0
        while ($true) {
            if (-not $zbxPass -and $Quick) {
                Say (T 'The Zabbix server adds this computer by itself within 1-2 minutes. If it does not appear, run this again and choose 2.' 'Zabbix server จะเพิ่มเครื่องนี้เองภายใน 1-2 นาที ถ้าไม่ขึ้น ให้รันซ้ำแล้วเลือกแบบ 2') 'Green'
                break
            }
            if (-not $zbxPass) {
                Say (T 'Skipped adding the host through the API (no Admin password given). Add it in the web page, or run this again.' 'ข้ามการเพิ่ม host อัตโนมัติ (ไม่ได้ใส่รหัส Admin) ให้เพิ่มเองในหน้าเว็บ หรือรันคำสั่งนี้ซ้ำแล้วใส่รหัส') 'Yellow'
                break
            }
            $res = Register-ZabbixHost $ZabbixServer $zbxPass $myIp
            if ($res -eq 'badpass' -and $tries -lt 2) {
                $tries++
                Say (T "Wrong Admin password. Try again ($tries/2), or press Enter to skip." "รหัส Admin ไม่ถูก ลองใหม่ (ครั้งที่ $tries/2) หรือกด Enter เพื่อข้าม") 'Yellow'
                $zbxPass = Read-AdminPass
                continue
            }
            if ($res -ne 'ok') { Say (T 'Could not add the host automatically; add it in the Zabbix web page (Data collection > Hosts > Create host).' 'เพิ่ม host อัตโนมัติไม่สำเร็จ ให้เพิ่มเองในหน้าเว็บ Zabbix (Data collection > Hosts > Create host)') 'Yellow' }
            break
        }
        $zbxPass = $null
    }
    if ($Wazuh)  { Install-WazuhAgent  $WazuhManager }

    Step (T 'Next' 'ขั้นต่อไป')
    if ($Zabbix) { Say (T "Zabbix: open Monitoring > Hosts and look for '$AgentName' (IP $myIp). The ZBX icon turns green within 1-2 minutes (press Reset on the filter if you do not see it)." "Zabbix: เปิดหน้าเว็บ > Monitoring > Hosts หาชื่อ '$AgentName' (IP $myIp) ไอคอน ZBX จะเป็นสีเขียวใน 1-2 นาที (ถ้าไม่เห็น กด Reset ที่ตัวกรอง)") }
    if ($Wazuh)  { Say (T "Wazuh : Agents page should show '$AgentName' as Active within a minute" "Wazuh : หน้า Agents จะเห็น '$AgentName' เป็น Active ภายในราว 1 นาที") }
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
