#!/usr/bin/env bash
# install-agents-linux.sh
# Installs Zabbix agent2 (8.0) and/or Wazuh agent (4.14) on a Linux host,
# points them at your servers and adds the host to Zabbix through its API.
# Every question comes with a short explanation of what to type.
#
# Supports: RHEL family 8/9 (Oracle Linux, Rocky, Alma, RHEL, CentOS Stream)
#           Debian 11/12/13, Ubuntu 20.04/22.04/24.04
#
# Usage (as root / via sudo):
#   sudo bash install-agents-linux.sh                       # interactive menu
#   sudo bash install-agents-linux.sh -z 10.10.10.129 -w 10.10.10.129 -t both
#   -q  quick: asks only for the server IP, finds out what runs there and installs the matching agents
#   -c  choose what to install, the name and the servers yourself
#   -t zabbix | wazuh | both    -n AGENT_NAME (default: hostname)
#   ZBX_ADMIN_PASS=...  Zabbix web Admin password (otherwise asked, hidden)
#   KIT_LANG=en | th    language of the explanations (default: Thai when the screen can show it)
#
# The agent must not be newer than the server. If the Zabbix server is older
# than 8.0 the script offers the agent version that matches the server.
#   ZBX_VERSION (default 8.0)   WAZUH_VERSION (default 4.14)

set -euo pipefail

ZBX_VERSION="${ZBX_VERSION:-8.0}"
WAZUH_VERSION="${WAZUH_VERSION:-4.14}"
SAFE='^[A-Za-z0-9._-]+$'
LOG="/var/log/install-agents-linux-$(date +%Y%m%d-%H%M%S).log"

ZBX_SERVER=""; WAZUH_MANAGER=""; AGENT_NAME="$(hostname -s 2>/dev/null || hostname)"; TARGET=""

# ---------- language: Thai when the terminal can show it (the black VM console cannot) ----------
if [ -n "${KIT_LANG:-}" ]; then [ "$KIT_LANG" = th ] && TH=1 || TH=0
elif [ "${TERM:-}" != linux ] && locale charmap 2>/dev/null | grep -qi '^utf-\?8$'; then TH=1
else TH=0; fi
t()    { if [ "$TH" = 1 ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$(t "$1" "${2:-$1}")"; }
ok()   { printf '\033[1;32m[OK]\033[0m %s\n' "$(t "$1" "${2:-$1}")"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$(t "$1" "${2:-$1}")"; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$(t "$1" "${2:-$1}")" >&2; exit 1; }
# explain "english" "thai": a framed note shown right before a question
explain() {
  printf '\n\033[1;33m  ┌─ %s\033[0m\n' "$(t "What to type" "ต้องใส่อะไร")"
  while IFS= read -r l; do printf '\033[1;33m  │\033[0m %s\n' "$l"; done <<<"$(t "$1" "$2")"
  printf '\033[1;33m  └─\033[0m\n'
}

[ "$(id -u)" -eq 0 ] || die "Run as root: sudo bash $0" "ต้องรันด้วย root: sudo bash $0"
exec > >(tee -a "$LOG") 2>&1

QUICK=""
while getopts "qcz:w:t:n:h" o; do
  case "$o" in
    q) QUICK=1 ;;
    c) QUICK=0 ;;
    z) ZBX_SERVER="$OPTARG" ;;
    w) WAZUH_MANAGER="$OPTARG" ;;
    t) TARGET="$OPTARG" ;;
    n) AGENT_NAME="$OPTARG"; NO_NAME_PROMPT=1 ;;
    *) echo "-q | -c | -t zabbix|wazuh|both  -z ZABBIX_IP  -w WAZUH_IP  -n NAME"; exit 0 ;;
  esac
done

# ---------- detect OS ----------
[ -r /etc/os-release ] || die "/etc/os-release not found"
# shellcheck disable=SC1091
. /etc/os-release
OSID="${ID:-}"; OSLIKE="${ID_LIKE:-}"; OSVER="${VERSION_ID:-}"; OSMAJOR="${OSVER%%.*}"
FAMILY=""
case " $OSID $OSLIKE " in
  *" rhel "*|*" fedora "*|*" centos "*) FAMILY="rpm" ;;
  *" debian "*|*" ubuntu "*)            FAMILY="deb" ;;
esac
[ -n "$FAMILY" ] || die "Unsupported distribution: $OSID" "ไม่รองรับระบบ $OSID"
PM=""
if [ "$FAMILY" = rpm ]; then
  if command -v dnf >/dev/null 2>&1; then PM=dnf; elif command -v yum >/dev/null 2>&1; then PM=yum; else die "dnf/yum not found"; fi
fi
ARCH="$(uname -m)"
OWN_IPS=" $(hostname -I 2>/dev/null) "
OWN_IPS_TXT=$(echo $OWN_IPS)
say "Detected: ${PRETTY_NAME:-$OSID $OSVER} ($ARCH) IP: ${OWN_IPS_TXT}" "เครื่องนี้: ${PRETTY_NAME:-$OSID $OSVER} ($ARCH) IP: ${OWN_IPS_TXT}"

# ---------- helpers ----------
valid() { [[ "$1" =~ $SAFE ]]; }
PY=""
for c in /usr/libexec/platform-python python3; do command -v "$c" >/dev/null 2>&1 && { PY="$c"; break; }; done

ask() { # ask VAR "prompt" [default]
  local __var="$1" __p="$2" __d="${3:-}" __v
  while true; do
    if [ -n "$__d" ]; then read -r -p "$__p [$__d]: " __v || true; __v="${__v:-$__d}"
    else read -r -p "$__p: " __v || true; fi
    if [ -n "$__v" ] && valid "$__v"; then printf -v "$__var" '%s' "$__v"; return; fi
    warn "Letters, digits, . _ - only. Try again." "ใช้ได้เฉพาะตัวอังกฤษ ตัวเลข . _ - ลองใหม่"
  done
}

tcp_ok() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; }

# check_server HOST "label" PORT... : the address must be an IP or a name this machine can resolve,
# and every port must answer. Prints why when it fails.
check_server() {
  local h="$1" label="$2"; shift 2
  if ! [[ "$h" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && ! getent hosts "$h" >/dev/null 2>&1; then
    warn "'$h' is not an IP address and this machine cannot resolve that name. Type the server's IP, for example 10.10.10.129" \
         "'$h' ไม่ใช่ IP และเครื่องนี้หาชื่อนี้ไม่เจอ (ชื่อเว็บอย่าง myHR ใช้ไม่ได้) ให้ใส่เป็นตัวเลข IP เช่น 10.10.10.129"
    return 1
  fi
  local p bad=0
  for p in "$@"; do
    if tcp_ok "$h" "$p"; then ok "$label: $h:$p reachable" "$label: ต่อ $h:$p ได้"
    else warn "$label: cannot reach $h:$p" "$label: ต่อ $h:$p ไม่ได้"; bad=1; fi
  done
  if [ $bad -eq 1 ]; then
    if [[ "$OWN_IPS" == *" $h "* ]]; then
      warn "$h is THIS machine's own IP. Type the IP of the server machine instead." \
           "$h คือ IP ของเครื่องนี้เอง ต้องใส่ IP ของเครื่อง server แทน"
    else
      warn "Check: the server is on, the IP is right, and its firewall allows port(s) $*" \
           "ตรวจว่า: เครื่อง server เปิดอยู่, IP ถูก, และ firewall ของ server เปิดพอร์ต $* แล้ว"
    fi
  fi
  return $bad
}

# ask_server VAR "label" "default" PORT... : ask until the server answers (or the user insists)
ask_server() {
  local __var="$1" label="$2" def="$3"; shift 3
  local cur="${!__var}" a
  while true; do
    [ -n "$cur" ] || ask cur "$label IP" "$def"
    if check_server "$cur" "$label" "$@"; then break; fi
    [ -t 0 ] || die "$label $cur is not reachable" "ต่อ $label $cur ไม่ได้"
    a=""; read -r -p "$(t "Press Enter to type the IP again, or type y to keep '$cur' anyway: " "กด Enter เพื่อพิมพ์ IP ใหม่ หรือพิมพ์ y เพื่อใช้ '$cur' ต่อไปเลย: ")" a || true
    case "$a" in y|Y|yes) break ;; esac
    cur=""; def=""
  done
  printf -v "$__var" '%s' "$cur"
}

# Zabbix version of the server (from its web API, no login needed); empty if unknown
zbx_api_version() {
  [ -n "$PY" ] || return 0
  ZS="$1" "$PY" - <<'PY' 2>/dev/null || true
import json, os, urllib.request
s = os.environ["ZS"]
for u in ("http://%s/api_jsonrpc.php" % s, "http://%s/zabbix/api_jsonrpc.php" % s, "http://%s:8080/api_jsonrpc.php" % s):
    try:
        b = json.dumps({"jsonrpc": "2.0", "method": "apiinfo.version", "params": {}, "id": 1}).encode()
        r = json.load(urllib.request.urlopen(urllib.request.Request(u, b, {"Content-Type": "application/json-rpc"}), timeout=8))
        print(r["result"]); break
    except Exception:
        pass
PY
}
ver_lt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]; }

ask_admin_pass() {
  explain \
"Zabbix Admin password: the password you use to log in to the Zabbix web page
(http://${ZBX_SERVER}/) with the user name Admin.
- Not this machine's root password, and not the database password.
- If nobody changed it yet, it is: zabbix
- The script uses it once to add this machine to Zabbix, and does not save it.
- Nothing appears on screen while you type; that is normal.
- Just press Enter to skip (then add the host yourself in the web page)." \
"รหัสผ่าน Admin ของ Zabbix: คือรหัสที่ใช้ล็อกอินหน้าเว็บ Zabbix
(http://${ZBX_SERVER}/) ด้วยชื่อผู้ใช้ Admin
- ไม่ใช่รหัส root ของเครื่องนี้ และไม่ใช่รหัสฐานข้อมูล
- ถ้ายังไม่เคยเปลี่ยน รหัสคือ zabbix
- สคริปต์ใช้รหัสนี้ครั้งเดียวเพื่อเพิ่มเครื่องนี้เข้า Zabbix และไม่บันทึกเก็บไว้
- ตอนพิมพ์จะไม่เห็นตัวอักษรขึ้นบนจอ เป็นเรื่องปกติ
- กด Enter เฉยๆ เพื่อข้าม (แล้วต้องไปเพิ่ม host เองในหน้าเว็บ)"
  ZBX_ADMIN_PASS=""
  read -rsp "$(t "Zabbix Admin password: " "รหัสผ่าน Admin ของ Zabbix: ")" ZBX_ADMIN_PASS || true; echo
}

fw_open_zabbix() {
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=${ZBX_SERVER} port port=10050 protocol=tcp accept" >/dev/null 2>&1 \
      && firewall-cmd --reload >/dev/null 2>&1 && ok "firewalld: 10050/tcp allowed from ${ZBX_SERVER}" "firewalld: เปิดพอร์ต 10050 ให้ ${ZBX_SERVER} แล้ว" \
      || warn "could not update firewalld" "แก้ firewalld ไม่สำเร็จ"
  elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow from "${ZBX_SERVER}" to any port 10050 proto tcp >/dev/null 2>&1 && ok "ufw: 10050/tcp allowed from ${ZBX_SERVER}" || warn "could not update ufw"
  else
    echo "$(t "No active host firewall detected; skipping 10050 rule." "ไม่พบ firewall ที่ทำงานอยู่ ข้ามการเปิดพอร์ต 10050")"
  fi
}

# ---------- quick: one question, the server IP ----------
if [ -z "$TARGET" ] && [ -z "$QUICK" ] && [ -t 0 ]; then
  explain \
"1 = Quick (recommended): asks only for the server IP, then installs by itself.
    It looks at what runs on that server and installs the matching agents.
2 = Choose: pick Zabbix or Wazuh, the agent name and each server yourself.
Type 1 or 2, or just press Enter for 1." \
"1 = แบบสั้น (แนะนำ): ถามแค่ IP ของ server แล้วลงให้เอง
    สคริปต์ดูเองว่า server นั้นมี Zabbix หรือ Wazuh แล้วลง agent ให้ตรงกัน
2 = เลือกเอง: เลือก Zabbix หรือ Wazuh ตั้งชื่อ และใส่ server แยกกันได้
พิมพ์ 1 หรือ 2 หรือกด Enter เฉยๆ เพื่อใช้แบบ 1"
  a=""; read -r -p "$(t "Install type [1]: " "แบบติดตั้ง [1]: ")" a || true
  case "$a" in 2*) QUICK=0 ;; *) QUICK=1 ;; esac
fi
if [ "$QUICK" = 1 ] && [ -z "$TARGET" ]; then
  SRV="${ZBX_SERVER:-$WAZUH_MANAGER}"
  [ -n "$SRV" ] || explain \
"Server IP: the number you type in the browser to open the Zabbix or Wazuh web page,
for example 10.10.10.129   (on the server, hostname -I shows it)
Not the site name, and not this machine's own IP (${OWN_IPS_TXT})." \
"IP ของ server: เลขที่พิมพ์ในเบราว์เซอร์เพื่อเปิดหน้าเว็บ Zabbix หรือ Wazuh
เช่น 10.10.10.129   (ดูที่เครื่อง server ด้วยคำสั่ง hostname -I)
ห้ามใส่ชื่อเว็บ และห้ามใส่ IP ของเครื่องนี้เอง (${OWN_IPS_TXT})"
  while true; do
    if [ -z "$SRV" ]; then [ -t 0 ] || die "Quick mode needs -z SERVER_IP when there is no terminal"; ask SRV "$(t "Server IP" "IP ของ server")"; fi
    HAS_Z=0; HAS_W=0
    if tcp_ok "$SRV" 10051; then HAS_Z=1; fi
    if tcp_ok "$SRV" 1514 && tcp_ok "$SRV" 1515; then HAS_W=1; fi
    [ $((HAS_Z + HAS_W)) -gt 0 ] && break
    check_server "$SRV" "server" 10051 1514 1515 || true
    [ -t 0 ] || exit 1
    SRV=""
  done
  if [ $HAS_Z -eq 1 ]; then ZBX_SERVER="$SRV"; TARGET=zabbix; fi
  if [ $HAS_W -eq 1 ]; then WAZUH_MANAGER="$SRV"; if [ $HAS_Z -eq 1 ]; then TARGET=both; else TARGET=wazuh; fi; fi
  ok "Found on $SRV: $TARGET" "ที่ $SRV พบ: $( [ $HAS_Z -eq 1 ] && printf 'Zabbix ' ; [ $HAS_W -eq 1 ] && printf 'Wazuh' ; true )"
  # every fresh VM is called localhost, and two agents cannot share a name
  if [ -z "${NO_NAME_PROMPT:-}" ] && [ "$AGENT_NAME" = localhost ]; then
    AGENT_NAME="linux-$(awk '{gsub(/\./,"-",$1); print $1}' <<<"$OWN_IPS_TXT")"
    ok "This machine is still called localhost, so the agent is named $AGENT_NAME" "เครื่องนี้ยังชื่อ localhost จึงตั้งชื่อ agent เป็น $AGENT_NAME"
  fi
  NO_NAME_PROMPT=1
else
  QUICK=0
fi

# ---------- menu / input (all questions first, then the install runs by itself) ----------
if [ -z "$TARGET" ]; then
  [ -t 0 ] || die "No -t given and no terminal for the menu"
  explain \
"Choose what to install on THIS machine:
  1 = Zabbix agent2 ${ZBX_VERSION}  (sends CPU, RAM, disk, network data to the Zabbix server)
  2 = Wazuh agent ${WAZUH_VERSION}   (sends security logs to the Wazuh server)
  3 = Both (most common)
Type the number and press Enter." \
"เลือกว่าจะติดตั้งอะไรบนเครื่องนี้:
  1 = Zabbix agent2 ${ZBX_VERSION}  (ส่งข้อมูล CPU, RAM, ดิสก์, เครือข่าย ไปที่ Zabbix server)
  2 = Wazuh agent ${WAZUH_VERSION}   (ส่ง log ด้านความปลอดภัยไปที่ Wazuh server)
  3 = ทั้งสองอย่าง (ใช้บ่อยสุด)
พิมพ์ตัวเลขแล้วกด Enter"
  c=""; read -r -p "$(t "Choose 1, 2 or 3: " "เลือก 1, 2 หรือ 3: ")" c || true
  case "$c" in 1) TARGET=zabbix ;; 2) TARGET=wazuh ;; 3) TARGET=both ;; *) die "Invalid choice" "เลือกไม่ถูกต้อง" ;; esac
fi
case "$TARGET" in zabbix|wazuh|both) ;; *) die "-t must be zabbix, wazuh or both" ;; esac

WANT_ZBX=0; WANT_WAZ=0
{ [ "$TARGET" = zabbix ] || [ "$TARGET" = both ]; } && WANT_ZBX=1
{ [ "$TARGET" = wazuh ]  || [ "$TARGET" = both ]; } && WANT_WAZ=1

if [ -t 0 ] && [ -z "${NO_NAME_PROMPT:-}" ]; then
  explain \
"Agent name: the name this machine will have in Zabbix and Wazuh.
- Press Enter to use the name in brackets (this machine's hostname).
- Or type another name: English letters, digits, . _ - only, no spaces.
- Use a different name for every machine." \
"ชื่อ agent: ชื่อที่จะแสดงในหน้า Zabbix และ Wazuh สำหรับเครื่องนี้
- กด Enter เพื่อใช้ชื่อในวงเล็บ (ชื่อเครื่องนี้)
- หรือพิมพ์ชื่อใหม่: ตัวอังกฤษ ตัวเลข . _ - เท่านั้น ห้ามเว้นวรรค
- แต่ละเครื่องต้องใช้ชื่อไม่ซ้ำกัน"
  ask AGENT_NAME "$(t "Agent name" "ชื่อ agent")" "$AGENT_NAME"
fi
valid "$AGENT_NAME" || die "Invalid agent name"

# Do not put the Wazuh agent on the Wazuh manager itself
if [ $WANT_WAZ -eq 1 ] && { [ -d /var/ossec/etc ] && systemctl list-unit-files 2>/dev/null | grep -q '^wazuh-manager'; }; then
  warn "This host runs wazuh-manager (it already monitors itself). Skipping Wazuh agent." "เครื่องนี้คือ Wazuh server อยู่แล้ว (ดูแลตัวเองอยู่) ข้าม Wazuh agent"
  WANT_WAZ=0
fi
if [ $WANT_ZBX -eq 1 ] && systemctl list-unit-files 2>/dev/null | grep -q '^zabbix-server'; then
  if systemctl is-active --quiet zabbix-agent 2>/dev/null; then
    warn "This host is the Zabbix server and zabbix-agent already runs here; skipping Zabbix agent2." "เครื่องนี้คือ Zabbix server และมี zabbix-agent อยู่แล้ว ข้าม Zabbix agent2"
    WANT_ZBX=0
  fi
fi

# ---------- server addresses (checked before installing anything) ----------
if [ $WANT_ZBX -eq 1 ]; then
  say "Zabbix server"
  [ -n "$ZBX_SERVER" ] || explain \
"Zabbix server IP: the IP address of the machine where the Zabbix SERVER is installed.
- It is the same number you type in the browser to open the Zabbix web page,
  for example 10.10.10.129
- Not sure? On the Zabbix server machine type:  hostname -I
- Type numbers only. Do not type the site name (like myHR) or a web address.
- Do not type this machine's own IP (${OWN_IPS_TXT})" \
"Zabbix server IP: เลข IP ของเครื่องที่ติดตั้ง Zabbix SERVER ไว้
- คือเลขเดียวกับที่พิมพ์ในเบราว์เซอร์เพื่อเปิดหน้าเว็บ Zabbix เช่น 10.10.10.129
- ไม่แน่ใจ ให้ไปพิมพ์ที่เครื่อง Zabbix server ว่า:  hostname -I
- ใส่เป็นตัวเลขเท่านั้น ห้ามใส่ชื่อเว็บ (เช่น myHR) หรือ http://
- ห้ามใส่ IP ของเครื่องนี้เอง (${OWN_IPS_TXT})"
  ask_server ZBX_SERVER "Zabbix server" "" 10051
  valid "$ZBX_SERVER" || die "Invalid Zabbix server value"

  # Match the agent to the server version (an agent newer than the server is not supported)
  SV="$(zbx_api_version "$ZBX_SERVER")"
  if [ -n "$SV" ]; then
    SVMM="$(cut -d. -f1,2 <<<"$SV")"
    ok "Zabbix server version $SV" "Zabbix server เป็นเวอร์ชัน $SV"
    if ver_lt "$SVMM" "$ZBX_VERSION"; then
      if [ -t 0 ] && [ "$QUICK" = 0 ]; then
        explain \
"The Zabbix server is version $SV, older than this agent ($ZBX_VERSION).
An agent newer than its server is not supported.
- Press Enter  = install agent $SVMM, to match the server (safe choice).
- Type $ZBX_VERSION = install agent $ZBX_VERSION anyway.
Better: upgrade the server first by running install-zabbix.sh on it (it keeps all data),
then run this command again on each machine." \
"Zabbix server เป็นเวอร์ชัน $SV ซึ่งเก่ากว่า agent ตัวนี้ ($ZBX_VERSION)
agent ที่ใหม่กว่า server ไม่รองรับอย่างเป็นทางการ
- กด Enter = ลง agent $SVMM ให้ตรงกับ server (ปลอดภัย)
- พิมพ์ $ZBX_VERSION = ลง agent $ZBX_VERSION ไปเลย
ทางที่ดีที่สุด: อัปเกรด server ก่อน โดยรัน install-zabbix.sh บนเครื่อง server (ข้อมูลเดิมอยู่ครบ)
แล้วค่อยรันคำสั่งนี้ซ้ำบนแต่ละเครื่อง"
        a=""; read -r -p "$(t "Agent version [$SVMM]: " "เวอร์ชัน agent [$SVMM]: ")" a || true
        [ "$a" = "$ZBX_VERSION" ] || ZBX_VERSION="$SVMM"
      else
        ZBX_VERSION="$SVMM"
      fi
      ok "Agent version: $ZBX_VERSION" "จะลง agent เวอร์ชัน $ZBX_VERSION"
    fi
  fi

  if [ -z "${ZBX_ADMIN_PASS:-}" ] && [ -t 0 ] && [ "$QUICK" = 0 ]; then ask_admin_pass; fi
fi
if [ $WANT_WAZ -eq 1 ]; then
  say "Wazuh manager" "Wazuh server (manager)"
  [ -n "$WAZUH_MANAGER" ] || explain \
"Wazuh manager IP: the IP address of the machine where the Wazuh SERVER is installed
(the address you open in the browser as https://<IP>/ for the Wazuh dashboard).
- If Zabbix and Wazuh are on the same server, just press Enter to use the IP in brackets.
- Numbers only, for example 10.10.10.129. Not this machine's own IP." \
"Wazuh manager IP: เลข IP ของเครื่องที่ติดตั้ง Wazuh SERVER ไว้
(คือเลขที่ใช้เปิดหน้าเว็บ Wazuh แบบ https://<IP>/)
- ถ้า Zabbix กับ Wazuh อยู่เครื่องเดียวกัน กด Enter เพื่อใช้ IP ในวงเล็บได้เลย
- ใส่ตัวเลขเท่านั้น เช่น 10.10.10.129 ห้ามใส่ IP ของเครื่องนี้เอง"
  ask_server WAZUH_MANAGER "Wazuh manager" "${ZBX_SERVER:-}" 1514 1515
  valid "$WAZUH_MANAGER" || die "Invalid Wazuh manager value"
fi
MY_IP=""
SRV_FOR_ROUTE="${ZBX_SERVER:-$WAZUH_MANAGER}"
[ -n "$SRV_FOR_ROUTE" ] && MY_IP=$(ip -4 route get "$(getent ahostsv4 "$SRV_FOR_ROUTE" | awk '{print $1; exit}')" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
[ -n "$MY_IP" ] || MY_IP=$(hostname -I 2>/dev/null | awk '{print $1}')

say "Installing now, no more questions" "เริ่มติดตั้ง ไม่มีคำถามเพิ่มแล้ว"

# ---------- Zabbix agent2 ----------
zbx_rpm_url() {
  local d
  case "$OSID" in ol) d=oracle ;; rocky) d=rocky ;; almalinux) d=alma ;; centos) d=centos ;; *) d=rhel ;; esac
  if ver_lt "$ZBX_VERSION" "7.0"; then
    echo "https://repo.zabbix.com/zabbix/${ZBX_VERSION}/rhel/${OSMAJOR}/x86_64/zabbix-release-${ZBX_VERSION}-1.el${OSMAJOR}.noarch.rpm"
  else
    echo "https://repo.zabbix.com/zabbix/${ZBX_VERSION}/release/${d}/${OSMAJOR}/noarch/zabbix-release-latest-${ZBX_VERSION}.el${OSMAJOR}.noarch.rpm"
  fi
}
zbx_deb_url() { # dist ver
  if ver_lt "$ZBX_VERSION" "7.0"; then
    echo "https://repo.zabbix.com/zabbix/${ZBX_VERSION}/$1/pool/main/z/zabbix-release/zabbix-release_${ZBX_VERSION}-1+$1$2_all.deb"
  else
    echo "https://repo.zabbix.com/zabbix/${ZBX_VERSION}/release/$1/pool/main/z/zabbix-release/zabbix-release_latest_${ZBX_VERSION}+$1$2_all.deb"
  fi
}

install_zabbix() {
  say "Installing Zabbix agent2 ${ZBX_VERSION}" "ติดตั้ง Zabbix agent2 ${ZBX_VERSION}"
  if [ "$FAMILY" = rpm ]; then
    case "$OSMAJOR" in 8|9|10) ;; *) die "Zabbix repo for EL${OSMAJOR} not handled by this script" ;; esac
    if [ "$(rpm -q --qf '%{VERSION}' zabbix-release 2>/dev/null || true)" != "$ZBX_VERSION" ]; then
      rpm -e --nodeps zabbix-release >/dev/null 2>&1 || true   # another Zabbix version's repo
      rpm -Uvh "$(zbx_rpm_url)" || die "Cannot install the Zabbix ${ZBX_VERSION} repository" "ติดตั้ง repo Zabbix ${ZBX_VERSION} ไม่สำเร็จ"
    fi
    # Some distros ship Zabbix in EPEL, which would win over the official repo
    if [ -f /etc/yum.repos.d/epel.repo ]; then
      grep -q 'excludepkgs=zabbix' /etc/yum.repos.d/epel.repo || sed -i '/^\[epel\]/a excludepkgs=zabbix*' /etc/yum.repos.d/epel.repo
    fi
    "$PM" clean all >/dev/null 2>&1 || true
    if rpm -q zabbix-agent2 >/dev/null 2>&1; then
      "$PM" distro-sync -y zabbix-agent2 2>/dev/null || "$PM" upgrade -y zabbix-agent2 || true
    else
      "$PM" install -y zabbix-agent2
    fi
  else
    command -v wget >/dev/null 2>&1 || { apt-get update -y; apt-get install -y wget ca-certificates; }
    local dist="$OSID" ver="$OSVER" f
    case "$dist" in ubuntu|debian) ;; *) dist=$( [[ " $OSLIKE " == *" ubuntu "* ]] && echo ubuntu || echo debian ) ;; esac
    [ "$dist" = debian ] && ver="$OSMAJOR"
    f="/tmp/zabbix-release.deb"
    wget -q -O "$f" "$(zbx_deb_url "$dist" "$ver")" \
      || die "Cannot download the Zabbix ${ZBX_VERSION} repository for ${dist} ${ver}" "ดาวน์โหลด repo Zabbix ${ZBX_VERSION} สำหรับ ${dist} ${ver} ไม่ได้"
    dpkg -i "$f"; rm -f "$f"
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades zabbix-agent2
  fi

  local conf=/etc/zabbix/zabbix_agent2.conf
  [ -f "$conf" ] || die "$conf not found after install"
  [ -f "${conf}.rpmnew" ] && mv -f "${conf}.rpmnew" "$conf"
  cp -n "$conf" "${conf}.orig"
  # HostMetadata=Linux lets the Zabbix server add this host by itself (see setup-autoreg.sh)
  sed -i -E "s|^Server=.*|Server=${ZBX_SERVER}|; s|^ServerActive=.*|ServerActive=${ZBX_SERVER}|; s|^Hostname=.*|Hostname=${AGENT_NAME}|; s|^HostMetadata=.*|HostMetadata=Linux|" "$conf"
  local k v
  for k in Server ServerActive Hostname HostMetadata; do
    case "$k" in Hostname) v="$AGENT_NAME" ;; HostMetadata) v="Linux" ;; *) v="$ZBX_SERVER" ;; esac
    grep -q "^${k}=" "$conf" || echo "${k}=${v}" >> "$conf"
  done
  fw_open_zabbix
  systemctl enable --now zabbix-agent2
  systemctl restart zabbix-agent2
  sleep 2
  if systemctl is-active --quiet zabbix-agent2; then ok "zabbix-agent2 $(zabbix_agent2 -V 2>/dev/null | awk 'NR==1{print $NF}') is running" "zabbix-agent2 $(zabbix_agent2 -V 2>/dev/null | awk 'NR==1{print $NF}') ทำงานแล้ว"
  else warn "zabbix-agent2 not running: journalctl -u zabbix-agent2 -n 30" "zabbix-agent2 ไม่ทำงาน ดู: journalctl -u zabbix-agent2 -n 30"; fi
  grep -E '^(Server|ServerActive|Hostname|HostMetadata)=' "$conf"
  register_zabbix
}

# ---------- add / update this host in Zabbix through its API ----------
# exit codes of the Python part: 0 ok, 1 other problem, 3 wrong Admin password
register_zabbix() {
  local tries=0 rc
  while true; do
    if [ -z "${ZBX_ADMIN_PASS:-}" ] && [ "$QUICK" = 1 ]; then
      ok "The Zabbix server adds this machine by itself within 1-2 minutes. If it does not appear, run this again and choose 2." \
         "Zabbix server จะเพิ่มเครื่องนี้เองภายใน 1-2 นาที ถ้าไม่ขึ้น ให้รันซ้ำแล้วเลือกแบบ 2"
      return 0
    fi
    if [ -z "${ZBX_ADMIN_PASS:-}" ]; then
      warn "Skipped adding the host through the API (no Admin password given). Add it in the web page, or run this command again." \
           "ข้ามการเพิ่ม host อัตโนมัติ (ไม่ได้ใส่รหัส Admin) ให้เพิ่มเองในหน้าเว็บ หรือรันคำสั่งนี้ซ้ำแล้วใส่รหัส"
      return 0
    fi
    [ -n "$PY" ] || { warn "Python not found; add the host in the Zabbix web page instead." "ไม่พบ Python ให้เพิ่ม host เองในหน้าเว็บ Zabbix"; return 0; }
    say "Adding '${AGENT_NAME}' (${MY_IP}) to Zabbix" "เพิ่ม '${AGENT_NAME}' (${MY_IP}) เข้า Zabbix"
    rc=0
    ZS="$ZBX_SERVER" ZN="$AGENT_NAME" ZIP="$MY_IP" ZPW="$ZBX_ADMIN_PASS" ZKIND=Linux "$PY" - <<'PY' || rc=$?
import json, os, sys, urllib.request
srv, name, ip, kind = os.environ["ZS"], os.environ["ZN"], os.environ["ZIP"], os.environ["ZKIND"]
GROUP = {"Linux": "Linux servers", "Windows": "Windows servers"}[kind]
TEMPLATES = ["%s by Zabbix agent active" % kind, "%s by Zabbix agent" % kind]
token = None; legacy = False
def call(url, method, params):
    body = {"jsonrpc": "2.0", "method": method, "params": params, "id": 1}
    h = {"Content-Type": "application/json-rpc"}
    if token:
        h["Authorization"] = "Bearer " + token
        if legacy: body["auth"] = token
    with urllib.request.urlopen(urllib.request.Request(url, json.dumps(body).encode(), h), timeout=20) as r:
        res = json.load(r)
    if "error" in res:
        raise RuntimeError("%s: %s" % (method, res["error"].get("data") or res["error"].get("message")))
    return res["result"]
url = ver = None
for u in ("http://%s/api_jsonrpc.php" % srv, "http://%s/zabbix/api_jsonrpc.php" % srv, "http://%s:8080/api_jsonrpc.php" % srv):
    try:
        ver = call(u, "apiinfo.version", {}); url = u; break
    except Exception:
        pass
if not url:
    print("[!] Zabbix web/API not reachable at http://%s/ ; add the host in the web page." % srv); sys.exit(1)
mj, mn = (int(x) for x in ver.split(".")[:2]); legacy = (mj, mn) < (6, 4)
try:
    token = call(url, "user.login", {("username" if (mj, mn) >= (5, 4) else "user"): "Admin", "password": os.environ["ZPW"]})
except RuntimeError as e:
    print("[!] Login as Admin failed: %s" % e); sys.exit(3)
try:
    iface = {"type": 1, "main": 1, "useip": 1, "ip": ip, "dns": "", "port": "10050"}
    h = call(url, "host.get", {"filter": {"host": [name]}, "output": ["hostid"], "selectParentTemplates": ["host"], "selectInterfaces": "extend"})
    if h:
        h = h[0]; hid = h["hostid"]
        # host.update with the full interface list works on 6.x, 7.x and 8.0
        # (hostinterface.update/create were removed in 8.0)
        ifs, done = [], False
        for i in h["interfaces"]:
            n = {k: i[k] for k in ("interfaceid", "type", "main", "useip", "ip", "dns", "port")}
            if str(i["type"]) == "2" and isinstance(i.get("details"), dict) and i["details"]:
                n["details"] = i["details"]
            if not done and str(i["type"]) == "1" and str(i["main"]) == "1":
                n["ip"], n["useip"], done = ip, 1, True
            ifs.append(n)
        if not done:
            ifs.append(iface)
        call(url, "host.update", {"hostid": hid, "interfaces": ifs})
        has = [t["host"] for t in h["parentTemplates"] if t["host"].startswith(kind + " by Zabbix agent")]
        if not has:
            for t in TEMPLATES:
                r = call(url, "template.get", {"filter": {"host": [t]}, "output": ["templateid"]})
                if r:
                    call(url, "host.massadd", {"hosts": [{"hostid": hid}], "templates": [{"templateid": r[0]["templateid"]}]}); has = [t]; break
        print("[OK] Host '%s' was already in Zabbix: IP set to %s, template %s" % (name, ip, ", ".join(has) or "-"))
    else:
        g = call(url, "hostgroup.get", {"filter": {"name": [GROUP]}, "output": ["groupid"]})
        gid = g[0]["groupid"] if g else call(url, "hostgroup.create", {"name": GROUP})["groupids"][0]
        tid = tname = None
        for t in TEMPLATES:
            r = call(url, "template.get", {"filter": {"host": [t]}, "output": ["templateid"]})
            if r: tid, tname = r[0]["templateid"], t; break
        params = {"host": name, "groups": [{"groupid": gid}], "interfaces": [iface]}
        if tid: params["templates"] = [{"templateid": tid}]
        call(url, "host.create", params)
        print("[OK] Host '%s' added to Zabbix (group '%s', template '%s', IP %s)" % (name, GROUP, tname, ip))
except RuntimeError as e:
    print("[!] %s" % e); sys.exit(1)
finally:
    try: call(url, "user.logout", [])
    except Exception: pass
PY
    [ $rc -eq 0 ] && return 0
    if [ $rc -eq 3 ] && [ -t 0 ] && [ $tries -lt 2 ]; then
      tries=$((tries + 1))
      warn "Wrong Admin password. Try again ($tries/2), or press Enter to skip." "รหัส Admin ไม่ถูก ลองใหม่ (ครั้งที่ $tries/2) หรือกด Enter เพื่อข้าม"
      ask_admin_pass
      continue
    fi
    warn "Could not add the host automatically; add it in the Zabbix web page (Data collection > Hosts > Create host)." \
         "เพิ่ม host อัตโนมัติไม่สำเร็จ ให้เพิ่มเองในหน้าเว็บ Zabbix (Data collection > Hosts > Create host)"
    return 0
  done
}

# ---------- Wazuh agent ----------
install_wazuh() {
  say "Installing Wazuh agent ${WAZUH_VERSION}.x" "ติดตั้ง Wazuh agent ${WAZUH_VERSION}.x"
  if [ "$FAMILY" = rpm ]; then
    rpm --import https://packages.wazuh.com/key/GPG-KEY-WAZUH
    cat > /etc/yum.repos.d/wazuh.repo <<'EOF'
[wazuh]
gpgcheck=1
gpgkey=https://packages.wazuh.com/key/GPG-KEY-WAZUH
enabled=1
name=EL-$releasever - Wazuh
baseurl=https://packages.wazuh.com/4.x/yum/
protect=1
EOF
    WAZUH_MANAGER="$WAZUH_MANAGER" WAZUH_AGENT_NAME="$AGENT_NAME" "$PM" install -y --disableexcludes=main "wazuh-agent-${WAZUH_VERSION}.*"
  else
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl gnupg apt-transport-https ca-certificates
    curl -fsSL https://packages.wazuh.com/key/GPG-KEY-WAZUH | gpg --batch --yes --no-default-keyring --keyring gnupg-ring:/usr/share/keyrings/wazuh.gpg --import
    chmod 644 /usr/share/keyrings/wazuh.gpg
    echo "deb [signed-by=/usr/share/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main" > /etc/apt/sources.list.d/wazuh.list
    apt-get update -y
    WAZUH_MANAGER="$WAZUH_MANAGER" WAZUH_AGENT_NAME="$AGENT_NAME" DEBIAN_FRONTEND=noninteractive apt-get install -y "wazuh-agent=${WAZUH_VERSION}.*"
  fi

  local conf=/var/ossec/etc/ossec.conf
  [ -f "$conf" ] || die "$conf not found after install"
  # Make sure the manager address is right even if the env var was ignored
  sed -i -E "s|<address>[^<]*</address>|<address>${WAZUH_MANAGER}</address>|" "$conf"
  systemctl daemon-reload
  systemctl enable --now wazuh-agent
  systemctl restart wazuh-agent
  sleep 3
  if systemctl is-active --quiet wazuh-agent; then ok "wazuh-agent is running" "wazuh-agent ทำงานแล้ว"; else warn "wazuh-agent not running: tail /var/ossec/logs/ossec.log"; fi
  grep -m1 '<address>' "$conf" || true
  # Wait for enrollment + connection to the manager (normally a few seconds)
  local i
  for i in $(seq 1 30); do
    if tail -n 50 /var/ossec/logs/ossec.log 2>/dev/null | grep -q "Connected to the server"; then
      ok "Wazuh agent connected to the manager ${WAZUH_MANAGER}" "Wazuh agent ต่อกับ server ${WAZUH_MANAGER} แล้ว"; break
    fi
    sleep 2
  done
  [ "$i" -lt 30 ] || warn "Not connected yet. Check: sudo tail -n 30 /var/ossec/logs/ossec.log" "ยังต่อไม่ติด ดู: sudo tail -n 30 /var/ossec/logs/ossec.log"
  # Hold the package so a routine 'update' cannot make the agent newer than the manager
  if [ "$FAMILY" = deb ]; then apt-mark hold wazuh-agent >/dev/null 2>&1 || true
  else grep -q 'excludepkgs=wazuh-agent' /etc/dnf/dnf.conf 2>/dev/null || { [ "$PM" = dnf ] && echo 'excludepkgs=wazuh-agent' >> /etc/dnf/dnf.conf || true; }
  fi
}

[ $WANT_ZBX -eq 1 ] && install_zabbix
[ $WANT_WAZ -eq 1 ] && install_wazuh

say "Done" "เสร็จแล้ว"
if [ "$TH" = 1 ]; then cat <<EOF

ขั้นต่อไป
  Zabbix : เปิดหน้าเว็บ Zabbix > Monitoring > Hosts หาชื่อ '${AGENT_NAME}' (IP ${MY_IP})
           ไอคอน ZBX จะเป็นสีเขียวภายใน 1-2 นาที (ถ้าไม่เห็น กดปุ่ม Reset ที่ตัวกรอง)
  Wazuh  : หน้าเว็บ Wazuh > Agents > '${AGENT_NAME}' จะเป็น Active ภายในราว 1 นาที

ไฟล์ log: ${LOG}
EOF
else cat <<EOF

Next steps
  Zabbix : open Monitoring > Hosts and look for '${AGENT_NAME}' (IP ${MY_IP}).
           The ZBX icon turns green within 1-2 minutes (press Reset on the filter if you do not see it).
  Wazuh  : Agents > '${AGENT_NAME}' should be Active within about 1 minute

Log: ${LOG}
EOF
fi
