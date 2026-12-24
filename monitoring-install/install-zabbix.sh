#!/usr/bin/env bash
# =====================================================================
# ติดตั้ง Zabbix 8.0 LTS + PostgreSQL 16 + Nginx บน Oracle Linux 8.x
# (ปรับจากคู่มือ "20240731_Zabbix_Install_Server_Zabbix.docx" ที่ใช้ 6.4)
#
# วิธีใช้ (รันด้วย root หรือ sudo บนเครื่องที่จะเป็น Zabbix server):
#   sudo bash install-zabbix.sh
#   ตอนเริ่มจะให้เลือก  1 = แบบสั้น (ไม่ถามอะไรเลย)  2 = เลือกเองว่าจะตัดส่วนไหนออก
#
# ตัวเลือก:
#   -q            แบบสั้น ไม่ถามอะไร: ใช้รหัส Admin เริ่มต้น (zabbix) และไม่แตะค่า IP
#   -c            เลือกเอง
#   -x 1,4        เลือกเอง และตัดส่วนตามเลขนี้ออก (1 agent บน server, 2 รับ agent อัตโนมัติ,
#                 3 เปลี่ยนรหัส Admin, 4 ล็อก IP)
#   ZBX_DB_PASS='...'            ตั้งรหัสฐานข้อมูลไว้ล่วงหน้า (ไม่ถาม)
#   ZBX_SERVER_NAME='...'        ชื่อเว็บใน nginx (ค่าเริ่มต้น zabbix-myhr.com)
#   KIT_LANG=en | th             บังคับภาษาของคำอธิบาย
#
# ถ้าเครื่องนี้มี Zabbix รุ่นเก่า (เช่น 6.4) อยู่แล้ว สคริปต์จะเสนออัปเกรดเป็น 8.0
# โดยสำรองฐานข้อมูลไว้ที่ /root/zabbix-backup-<วันเวลา>/ ก่อนเสมอ
# =====================================================================
set -euo pipefail

ZBX_VERSION="8.0"
ZBX_SERVER_NAME="${ZBX_SERVER_NAME:-zabbix-myhr.com}"
ZBX_REPO_URL="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/release/oracle/8/noarch/zabbix-release-latest-${ZBX_VERSION}.el8.noarch.rpm"
PGDG_URL="https://download.postgresql.org/pub/repos/yum/reporpms/EL-8-x86_64/pgdg-redhat-repo-latest.noarch.rpm"

# ---------- ภาษา: ไทยเมื่อจอแสดงภาษาไทยได้ (คอนโซลดำของ VM แสดงไม่ได้ จึงใช้อังกฤษ) ----------
if [[ -n "${KIT_LANG:-}" ]]; then [[ "$KIT_LANG" == th ]] && TH=1 || TH=0
elif [[ "${TERM:-}" != linux ]] && locale charmap 2>/dev/null | grep -qi '^utf-\?8$'; then TH=1
else TH=0; fi
t()       { if (( TH )); then printf '%s' "$2"; else printf '%s' "$1"; fi; }
step()    { printf '\n\033[1;36m==> %s\033[0m\n' "$(t "$1" "$2")"; }
ok()      { printf '\033[1;32m[OK]\033[0m %s\n' "$(t "$1" "$2")"; }
warn()    { printf '\033[1;33m[!]\033[0m %s\n' "$(t "$1" "$2")"; }
die()     { printf '\033[1;31m[ERROR]\033[0m %s\n' "$(t "$1" "$2")" >&2; exit 1; }
# explain "english text" "thai text" : กรอบคำอธิบายก่อนถามข้อมูล
explain() {
  printf '\n\033[1;33m  ┌─ %s\033[0m\n' "$(t "What to type" "ต้องใส่อะไร")"
  while IFS= read -r l; do printf '\033[1;33m  │\033[0m %s\n' "$l"; done <<<"$(t "$1" "$2")"
  printf '\033[1;33m  └─\033[0m\n'
}

# ---------- ตรวจก่อนเริ่ม ----------
[[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0" "ต้องรันด้วย root: sudo bash $0"
command -v dnf >/dev/null || die "This script is for Oracle Linux / RHEL 8 (dnf required)" "สคริปต์นี้ใช้กับ Oracle Linux / RHEL 8 (ต้องมี dnf)"
. /etc/os-release
[[ "${VERSION_ID%%.*}" == "8" ]] || die "This script is for EL 8, this machine is $PRETTY_NAME" "สคริปต์นี้สำหรับ EL 8 แต่เครื่องนี้คือ $PRETTY_NAME"
MY_IP=$(hostname -I 2>/dev/null | awk '{print $1}')

QUICK=""; SKIP=""; SKIP_SET=0
while getopts "qcx:h" o; do
  case "$o" in
    q) QUICK=1 ;;
    c) QUICK=0 ;;
    x) QUICK=0; SKIP="$OPTARG"; SKIP_SET=1 ;;
    *) echo "-q | -c | -x 1,2,3,4"; exit 0 ;;
  esac
done
[[ "$SKIP" =~ ^[1-4,\ ]*$ ]] || die "-x takes numbers 1 to 4, for example -x 1,4" "-x ใส่ได้เฉพาะเลข 1 ถึง 4 เช่น -x 1,4"

# เปิด module stream ที่ Zabbix 8.0 ต้องการ (PHP 8.2+, Nginx 1.20+) ถ้ามีของเดิมจะสลับให้
use_stream() { # use_stream module pkg stream...
  local m="$1" pkg="$2" s; shift 2
  for s in "$@"; do
    if dnf -q module list "$m" 2>/dev/null | awk -v m="$m" '$1==m{print $2}' | grep -qx "$s"; then
      if rpm -q "$pkg" >/dev/null 2>&1; then
        dnf -y module switch-to "$m:$s" || { dnf -y module reset "$m"; dnf -y module enable "$m:$s"; dnf -y distro-sync "${m}*"; }
      else
        dnf -y module reset "$m" && dnf -y module enable "$m:$s"
      fi
      ok "$m $s enabled" "เปิดใช้ $m $s แล้ว"; return 0
    fi
  done
  die "No $m stream $* found. Update the system first: dnf -y update" \
      "ไม่พบ $m เวอร์ชัน $* ให้อัปเดตเครื่องก่อน: dnf -y update"
}

# Zabbix 8.0 ต้องใช้ fping ซึ่ง repo ของ Zabbix ไม่มีแล้ว (6.4 เคยมี) จึงดึงจาก EPEL
# เปิด EPEL เฉพาะตอนลง fping และกันไม่ให้ EPEL ให้แพ็กเกจ zabbix แทน repo ทางการ
ensure_fping() {
  rpm -q fping >/dev/null 2>&1 && return 0
  dnf install -y fping >/dev/null 2>&1 && return 0
  local repo
  if [[ "${ID:-}" == ol ]]; then
    dnf install -y oracle-epel-release-el8; repo=ol8_developer_EPEL
  else
    rpm -q epel-release >/dev/null 2>&1 || dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-8.noarch.rpm
    repo=epel
  fi
  local f
  for f in /etc/yum.repos.d/*.repo; do
    grep -q "^\[$repo\]" "$f" || continue
    grep -q 'excludepkgs=zabbix' "$f" || sed -i "/^\[$repo\]/a excludepkgs=zabbix*" "$f"
    dnf config-manager --set-disabled "$repo" >/dev/null 2>&1 || true
  done
  dnf install -y --enablerepo="$repo" fping || die "Could not install fping from EPEL" "ติดตั้ง fping จาก EPEL ไม่สำเร็จ"
  ok "fping installed (from EPEL)" "ติดตั้ง fping แล้ว (จาก EPEL)"
}

# ไฟล์ config ใหม่จากแพ็กเกจ (.rpmnew) แทนของเดิม แล้วคัดค่าที่เราตั้งเองกลับมา
adopt_rpmnew() { # adopt_rpmnew file key...
  local f="$1" k v; shift
  [[ -f "$f.rpmnew" ]] || return 0
  cp -a "$f" "$f.before-${ZBX_VERSION}"
  local keep=""; for k in "$@"; do v=$(grep -E "^${k}=" "$f" || true); [[ -n "$v" ]] && keep+="$v"$'\n'; done
  mv -f "$f.rpmnew" "$f"
  for k in "$@"; do sed -i "/^${k}=/d" "$f"; done
  [[ -n "$keep" ]] && printf '%s' "$keep" >> "$f"
  echo "  $f <- $(t "new default file, kept:" "ใช้ไฟล์ใหม่ และคงค่า:") $*"
}

# ---------- เครื่องนี้มี Zabbix อยู่แล้วหรือยัง ----------
OLD_VER=""
rpm -q zabbix-server-pgsql >/dev/null 2>&1 && OLD_VER=$(rpm -q --qf '%{VERSION}' zabbix-server-pgsql)
MODE=install
if [[ -n "$OLD_VER" && "${OLD_VER%%.*}" -lt 8 ]]; then
  MODE=upgrade
  explain \
"This machine already has Zabbix $OLD_VER.
The script can upgrade it to Zabbix $ZBX_VERSION and keep everything:
hosts, history, users and the Admin password stay the same.
Before changing anything it backs up the database to /root/zabbix-backup-<date>/
The web page is unavailable for a few minutes while the database is upgraded.
Type y and press Enter to upgrade, or just press Enter to cancel." \
"เครื่องนี้มี Zabbix $OLD_VER อยู่แล้ว
สคริปต์จะอัปเกรดเป็น Zabbix $ZBX_VERSION ให้ โดยข้อมูลเดิมยังอยู่ครบ
(host ประวัติข้อมูล ผู้ใช้ และรหัสผ่าน Admin เหมือนเดิม)
ก่อนแก้อะไร จะสำรองฐานข้อมูลไว้ที่ /root/zabbix-backup-<วันเวลา>/
ระหว่างอัปเกรดฐานข้อมูล หน้าเว็บจะใช้ไม่ได้สักครู่ (ไม่กี่นาที)
พิมพ์ y แล้วกด Enter เพื่ออัปเกรด หรือกด Enter เฉยๆ เพื่อยกเลิก"
  a=""; read -r -p "$(t "Upgrade Zabbix $OLD_VER to $ZBX_VERSION? [y/N] " "อัปเกรด Zabbix $OLD_VER เป็น $ZBX_VERSION ไหม? [y/N] ")" a || true
  [[ "$a" =~ ^[Yy] ]] || { echo "$(t "Nothing changed." "ยกเลิก ไม่ได้แก้อะไร")"; exit 0; }
fi

# =====================================================================
# เลือกแบบติดตั้ง แล้วถามเฉพาะที่จำเป็น จากนั้นสคริปต์ทำเองจนจบ
# =====================================================================
DB_PW_FILE=/root/zabbix-db-password.txt
ZBX_ADMIN_NEW="${ZBX_ADMIN_NEW:-}"
WANT_AGENT=1; WANT_AUTOREG=1; WANT_ADMIN=0; WANT_IP=0

if [[ $MODE == install ]]; then
  if [[ -z "$QUICK" && -t 0 ]]; then
    explain \
"1 = Quick (recommended): no more questions.
    Installs the server, database and web page, and accepts new agents by itself.
    Log in with Admin / zabbix, then change that password in the web page.
2 = Choose: see the list of optional parts and leave out the ones you do not want.
Type 1 or 2, or just press Enter for 1." \
"1 = แบบสั้น (แนะนำ): ไม่ถามอะไรอีกเลย
    ลง server ฐานข้อมูล หน้าเว็บ และให้รับ agent ใหม่อัตโนมัติ
    ล็อกอินด้วย Admin / zabbix แล้วค่อยเปลี่ยนรหัสในหน้าเว็บ
2 = เลือกเอง: ดูรายการส่วนเสริม แล้วตัดส่วนที่ไม่เอาออก
พิมพ์ 1 หรือ 2 หรือกด Enter เฉยๆ เพื่อใช้แบบ 1"
    a=""; read -r -p "$(t "Install type [1]: " "แบบติดตั้ง [1]: ")" a || true
    [[ "$a" == 2* ]] && QUICK=0 || QUICK=1
  fi
  if [[ "${QUICK:-1}" == 0 ]]; then
    if [[ $SKIP_SET == 0 && -t 0 ]]; then
      explain \
"The server, database and web page are always installed. These parts are optional:
  1  agent on this server (without it, the host \"Zabbix server\" stays red)
  2  accept new agents automatically (without it, add every host by hand)
  3  change the Admin password now (without it, it stays zabbix)
  4  lock this server's IP (${MY_IP}) so it does not change
Type the numbers you want to LEAVE OUT, for example 1,4
Or just press Enter to install all of them." \
"server ฐานข้อมูล และหน้าเว็บ ลงให้เสมอ ส่วนเสริมที่ตัดออกได้มีดังนี้
  1  agent บนเครื่อง server นี้ (ถ้าตัด host ชื่อ \"Zabbix server\" จะเป็นสีแดง)
  2  รับ agent ใหม่อัตโนมัติ (ถ้าตัด ต้องเพิ่ม host เองทุกเครื่อง)
  3  เปลี่ยนรหัส Admin ตอนนี้เลย (ถ้าตัด รหัสยังเป็น zabbix)
  4  ล็อก IP ของ server นี้ (${MY_IP}) ไม่ให้เปลี่ยน
พิมพ์เลขของส่วนที่จะ \"ตัดออก\" เช่น 1,4
หรือกด Enter เฉยๆ เพื่อลงครบทุกส่วน"
      while true; do
        SKIP=""; read -r -p "$(t "Leave out: " "ตัดออก: ")" SKIP || true
        [[ "$SKIP" =~ ^[1-4,\ ]*$ ]] && break
        warn "Numbers 1 to 4 only, for example 1,4" "ใส่ได้เฉพาะเลข 1 ถึง 4 เช่น 1,4"
      done
    fi
    [[ "$SKIP" == *1* ]] && WANT_AGENT=0
    [[ "$SKIP" == *2* ]] && WANT_AUTOREG=0
    [[ "$SKIP" == *3* ]] || WANT_ADMIN=1
    [[ "$SKIP" == *4* ]] || WANT_IP=1
  fi
  [[ "${LOCK_IP:-}" == yes ]] && WANT_IP=1

  # รหัสฐานข้อมูล: Zabbix ใช้เองภายใน ไม่มีใครต้องพิมพ์ จึงสร้างให้เสมอ
  if [[ -z "${ZBX_DB_PASS:-}" ]]; then
    ZBX_DB_PASS="$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-24)"
  fi
  ( umask 077; printf 'Zabbix database user: zabbix\nPassword: %s\n' "$ZBX_DB_PASS" > "$DB_PW_FILE" )

  if [[ $WANT_ADMIN == 1 && -t 0 && -z "$ZBX_ADMIN_NEW" ]]; then
    explain \
"New password for the Zabbix web page (user name: Admin).
- At least 8 characters, not too simple, without the words zabbix or admin.
- Type it, then type it again. Nothing appears on screen; that is normal.
- Or just press Enter to keep zabbix for now (change it later in the web page)." \
"ตั้งรหัสผ่านใหม่ของหน้าเว็บ Zabbix (ชื่อผู้ใช้ Admin)
- อย่างน้อย 8 ตัว ไม่ง่ายเกินไป ห้ามมีคำว่า zabbix หรือ admin
- พิมพ์แล้วพิมพ์ซ้ำอีกครั้ง ตอนพิมพ์จะไม่เห็นตัวอักษร เป็นเรื่องปกติ
- หรือกด Enter เพื่อใช้ zabbix ไปก่อน (เปลี่ยนทีหลังในหน้าเว็บได้)"
    while true; do
      ZBX_ADMIN_NEW=""; read -rsp "$(t "New Admin password (Enter = keep zabbix): " "รหัส Admin ใหม่ (Enter = ใช้ zabbix ไปก่อน): ")" ZBX_ADMIN_NEW || true; echo
      [[ -z "$ZBX_ADMIN_NEW" ]] && break
      read -rsp "$(t "Type it again: " "พิมพ์ซ้ำอีกครั้ง: ")" _PW2 || true; echo
      if [[ "$ZBX_ADMIN_NEW" != "$_PW2" ]]; then warn "Passwords do not match, try again" "รหัสสองครั้งไม่ตรงกัน ลองใหม่"
      elif (( ${#ZBX_ADMIN_NEW} < 8 )); then warn "Too short (min 8 characters), try again" "สั้นเกินไป (อย่างน้อย 8 ตัว) ลองใหม่"
      elif [[ "${ZBX_ADMIN_NEW,,}" == *zabbix* || "${ZBX_ADMIN_NEW,,}" == *admin* ]]; then warn "Must not contain 'zabbix' or 'admin', try again" "ห้ามมีคำว่า zabbix หรือ admin ลองใหม่"
      else break; fi
    done
    unset _PW2
  fi
fi

# IP มาจาก DHCP หรือไม่ (ล็อกให้เฉพาะเมื่อเลือกไว้ ถ้าไม่เลือกจะเตือนตอนจบ)
NM_CON=""; NM_DEV=""; IP_DHCP=0
if command -v nmcli >/dev/null 2>&1; then
  NM_DEV=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n "$NM_DEV" ]] && NM_CON=$(nmcli -t -f NAME,DEVICE con show --active | awk -F: -v d="$NM_DEV" '$NF==d{sub(":" d "$",""); print; exit}')
  [[ -n "$NM_CON" && "$(nmcli -g ipv4.method con show "$NM_CON" 2>/dev/null)" == auto ]] && IP_DHCP=1
fi
echo
ok "The rest runs by itself (about 5-10 minutes)." "ที่เหลือสคริปต์ทำเองจนจบ (ประมาณ 5-10 นาที)"

# เช็กอินเทอร์เน็ตก่อนเริ่ม จะได้ไม่ล้มกลางทาง
if ! curl -sfI --max-time 15 https://repo.zabbix.com/ >/dev/null; then
  die "Cannot reach repo.zabbix.com. Check the internet/DNS: ping -c 3 8.8.8.8 and cat /etc/resolv.conf" \
      "ต่อ repo.zabbix.com ไม่ได้ ตรวจอินเทอร์เน็ต/DNS: ping -c 3 8.8.8.8 และ cat /etc/resolv.conf"
fi

step "Machine" "ข้อมูลเครื่อง"
echo "$PRETTY_NAME | $(uname -m) | IP ${MY_IP:-?} | Zabbix ${OLD_VER:-$(t "not installed" "ยังไม่ได้ติดตั้ง")} -> $ZBX_VERSION"

# =====================================================================
# อัปเกรดจากรุ่นเก่า
# =====================================================================
if [[ $MODE == upgrade ]]; then
  BK="/root/zabbix-backup-$(date +%Y%m%d-%H%M%S)"
  step "Back up database and settings to $BK" "สำรองฐานข้อมูลและไฟล์ตั้งค่าไว้ที่ $BK"
  mkdir -p "$BK"; chmod 700 "$BK"
  systemctl stop zabbix-server
  sudo -u postgres pg_dump -Fc zabbix > "$BK/zabbix.dump"
  cp -a /etc/zabbix "$BK/etc-zabbix"
  cp -a /etc/nginx/conf.d/zabbix.conf "$BK/" 2>/dev/null || true
  ls -lh "$BK/zabbix.dump"
  ok "Backup done. Restore if needed: pg_restore -d zabbix --clean $BK/zabbix.dump" \
     "สำรองเสร็จ ถ้าต้องการคืนค่า: pg_restore -d zabbix --clean $BK/zabbix.dump"

  step "Zabbix $ZBX_VERSION repository" "เปลี่ยน repo เป็น Zabbix $ZBX_VERSION"
  rpm -Uvh "$ZBX_REPO_URL" || true
  [[ "$(rpm -q --qf '%{VERSION}' zabbix-release)" == ${ZBX_VERSION}* ]] || die "Could not install the Zabbix $ZBX_VERSION repository" "ติดตั้ง repo Zabbix $ZBX_VERSION ไม่สำเร็จ"
  dnf clean all

  step "PHP 8.2 and Nginx 1.24 (required by Zabbix $ZBX_VERSION)" "PHP 8.2 และ Nginx 1.24 (Zabbix $ZBX_VERSION ต้องใช้)"
  use_stream php php-common 8.2 8.3
  use_stream nginx nginx 1.24 1.22

  step "Upgrade Zabbix packages" "อัปเกรดแพ็กเกจ Zabbix"
  ensure_fping
  dnf upgrade -y 'zabbix-*'
  dnf install -y zabbix-server-pgsql zabbix-web-pgsql zabbix-nginx-conf zabbix-sql-scripts zabbix-selinux-policy zabbix-agent

  step "Config files" "ไฟล์ตั้งค่า"
  adopt_rpmnew /etc/zabbix/zabbix_server.conf DBHost DBName DBSchema DBUser DBPassword DBPort
  adopt_rpmnew /etc/zabbix/zabbix_agentd.conf Server ServerActive Hostname HostMetadata
  adopt_rpmnew /etc/nginx/conf.d/zabbix.conf
  adopt_rpmnew /etc/php-fpm.d/zabbix.conf
fi

# =====================================================================
# ติดตั้งใหม่: PostgreSQL 16 + Zabbix
# =====================================================================
if [[ $MODE == install ]]; then
  step "PostgreSQL repository (PGDG)" "เพิ่ม repo PostgreSQL (PGDG)"
  dnf install -y "$PGDG_URL"
  dnf -qy module disable postgresql
  step "Install postgresql16-server" "ติดตั้ง postgresql16-server"
  dnf install -y postgresql16-server
  if [[ ! -f /var/lib/pgsql/16/data/PG_VERSION ]]; then
    /usr/pgsql-16/bin/postgresql-16-setup initdb
  else
    echo "$(t "Data directory exists, skipping initdb" "มี data directory แล้ว ข้าม initdb")"
  fi
  systemctl enable --now postgresql-16
  psql --version

  step "PHP 8.2 and Nginx 1.24 (required by Zabbix $ZBX_VERSION)" "PHP 8.2 และ Nginx 1.24 (Zabbix $ZBX_VERSION ต้องใช้)"
  use_stream php php-common 8.2 8.3
  use_stream nginx nginx 1.24 1.22

  step "Zabbix $ZBX_VERSION repository" "เพิ่ม repo Zabbix $ZBX_VERSION"
  rpm -Uvh "$ZBX_REPO_URL" || true   # rpm คืน error ถ้าติดตั้งอยู่แล้ว
  [[ "$(rpm -q --qf '%{VERSION}' zabbix-release 2>/dev/null)" == ${ZBX_VERSION}* ]] || die "Could not install the Zabbix $ZBX_VERSION repository" "ติดตั้ง repo Zabbix $ZBX_VERSION ไม่สำเร็จ"
  dnf clean all

  step "Install Zabbix packages" "ติดตั้งแพ็กเกจ Zabbix"
  ensure_fping
  PKGS=(zabbix-server-pgsql zabbix-web-pgsql zabbix-nginx-conf zabbix-sql-scripts zabbix-selinux-policy)
  [[ $WANT_AGENT == 1 ]] && PKGS+=(zabbix-agent)
  dnf install -y "${PKGS[@]}"

  step "Database user and database 'zabbix'" "สร้าง user และ database zabbix"
  if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='zabbix'" | grep -q 1; then
    sudo -u postgres psql -v pw="$ZBX_DB_PASS" -f - <<'SQL'
CREATE ROLE zabbix LOGIN PASSWORD :'pw';
SQL
  else
    # มี role อยู่แล้ว: ตั้งรหัสใหม่ให้ตรงกับไฟล์ตั้งค่า (ใช้แก้กรณีลืมรหัสฐานข้อมูลได้ด้วย)
    sudo -u postgres psql -v pw="$ZBX_DB_PASS" -f - <<'SQL'
ALTER ROLE zabbix PASSWORD :'pw';
SQL
    echo "$(t "User zabbix exists; its password was set again" "มี user zabbix อยู่แล้ว ตั้งรหัสให้ใหม่")"
  fi
  if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='zabbix'" | grep -q 1; then
    sudo -u postgres createdb -O zabbix zabbix
    SCHEMA=""
    for f in /usr/share/zabbix/sql-scripts/postgresql/server.sql.gz /usr/share/zabbix-sql-scripts/postgresql/server.sql.gz; do
      [[ -f "$f" ]] && { SCHEMA="$f"; break; }
    done
    [[ -n "$SCHEMA" ]] || die "server.sql.gz not found" "ไม่พบไฟล์ server.sql.gz"
    step "Import schema (takes a few minutes)" "นำเข้าโครงสร้างฐานข้อมูล (ใช้เวลาสักครู่)"
    zcat "$SCHEMA" | sudo -u zabbix psql -q zabbix >/dev/null
  else
    echo "$(t "Database zabbix exists, skipping import" "มี database zabbix อยู่แล้ว ข้ามการนำเข้า")"
  fi

  sed -i '/^DBPassword=/d' /etc/zabbix/zabbix_server.conf
  printf 'DBPassword=%s\n' "$ZBX_DB_PASS" >> /etc/zabbix/zabbix_server.conf
  chmod 640 /etc/zabbix/zabbix_server.conf
fi

# =====================================================================
# Nginx: Zabbix ใช้พอร์ต 80, nginx default ย้ายไป 8080
# =====================================================================
step "Nginx: Zabbix web on port 80" "Nginx: ให้เว็บ Zabbix ใช้พอร์ต 80"
ZCONF=/etc/nginx/conf.d/zabbix.conf
cp -n "$ZCONF" "$ZCONF.orig"
sed -i -E "s/^[[:space:]]*#?[[:space:]]*listen[[:space:]]+[0-9]+;/        listen          80;/" "$ZCONF"
sed -i -E "s/^[[:space:]]*#?[[:space:]]*server_name[[:space:]]+[^;]+;/        server_name     ${ZBX_SERVER_NAME};/" "$ZCONF"
grep -nE '^\s*(listen|server_name)' "$ZCONF"
cp -n /etc/nginx/nginx.conf /etc/nginx/nginx.conf.orig
sed -i -E 's/^([[:space:]]*listen[[:space:]]+)80 default_server;/\18080 default_server;/' /etc/nginx/nginx.conf
sed -i -E 's/^([[:space:]]*listen[[:space:]]+\[::\]:)80 default_server;/\18080 default_server;/' /etc/nginx/nginx.conf
nginx -t

if command -v selinuxenabled >/dev/null && selinuxenabled; then
  step "SELinux" "ตั้งค่า SELinux"
  dnf install -y policycoreutils-python-utils >/dev/null
  if ! semanage port -l | grep -E '^http_port_t' | grep -qw 8080; then
    semanage port -a -t http_port_t -p tcp 8080 2>/dev/null || semanage port -m -t http_port_t -p tcp 8080
  fi
  setsebool -P httpd_can_network_connect_db on
  setsebool -P httpd_can_connect_zabbix on 2>/dev/null || true
  setsebool -P zabbix_can_network on 2>/dev/null || true
fi

if systemctl is-active --quiet firewalld; then
  step "Firewall: open 80, 443, 10051" "Firewall: เปิดพอร์ต 80, 443, 10051"
  firewall-cmd --add-service={http,https} --permanent
  firewall-cmd --add-port=10051/tcp --permanent
  firewall-cmd --reload
fi

# PHP time zone (หน้าเว็บใช้ค่านี้)
PHPPOOL=/etc/php-fpm.d/zabbix.conf
if [[ -f "$PHPPOOL" ]]; then
  sed -i '/date\.timezone/d' "$PHPPOOL"
  echo "php_value[date.timezone] = ${ZBX_TZ:-Asia/Bangkok}" >> "$PHPPOOL"
fi

PY=/usr/libexec/platform-python; [[ -x $PY ]] || PY=python3
WEBCONF=/etc/zabbix/web/zabbix.conf.php

if [[ $MODE == install ]]; then
  # ---------- ทดสอบว่ารหัสฐานข้อมูลใช้ได้จริง (แบบเดียวกับที่เว็บต่อ) ถ้าไม่ได้ให้แก้เอง ----------
  step "Test the database login" "ทดสอบล็อกอินฐานข้อมูล"
  db_test() { PGPASSWORD="$ZBX_DB_PASS" psql -h localhost -U zabbix -d zabbix -tAc 'select 1' 2>&1; }
  if ! out=$(db_test) || [[ "$out" != 1 ]]; then
    warn "First try failed ($out); fixing PostgreSQL access rules" "ครั้งแรกไม่ผ่าน ($out) กำลังแก้สิทธิ์การเข้าฐานข้อมูล"
    HBA=$(sudo -u postgres psql -tAc 'show hba_file')
    cp -n "$HBA" "$HBA.orig"
    sed -i '/^host[[:space:]]\+zabbix[[:space:]]\+zabbix[[:space:]]/d' "$HBA"
    sed -i "0,/^[[:space:]]*\(local\|host\)/s//host    zabbix  zabbix  127.0.0.1\/32    scram-sha-256\nhost    zabbix  zabbix  ::1\/128         scram-sha-256\n&/" "$HBA"
    sudo -u postgres psql -qc "ALTER SYSTEM SET password_encryption = 'scram-sha-256'" >/dev/null
    systemctl reload postgresql-16
    sudo -u postgres psql -q -v pw="$ZBX_DB_PASS" -f - <<'SQL'
SET password_encryption = 'scram-sha-256';
ALTER ROLE zabbix WITH LOGIN PASSWORD :'pw';
SQL
    out=$(db_test) || true
    [[ "$out" == 1 ]] || die "The database still refuses the password: $out" "ฐานข้อมูลยังไม่รับรหัส: $out"
  fi
  ok "Database login works" "ล็อกอินฐานข้อมูลได้"

  # ---------- เขียนไฟล์ตั้งค่าหน้าเว็บเอง แทนการกด wizard ----------
  step "Web front-end settings (no setup pages to fill in)" "ตั้งค่าหน้าเว็บให้เลย (ไม่ต้องกรอกหน้า setup)"
  EXAMPLE=$(rpm -ql zabbix-web 2>/dev/null | grep -m1 'zabbix\.conf\.php\.example$' || true)
  ZPW="$ZBX_DB_PASS" ZNAME="${ZBX_UI_NAME:-Zabbix}" EX="$EXAMPLE" OUT="$WEBCONF" "$PY" - <<'PY'
import os, re
pw, name, ex, out = os.environ["ZPW"], os.environ["ZNAME"], os.environ["EX"], os.environ["OUT"]
q = lambda v: "'" + v.replace("\\", "\\\\").replace("'", "\\'") + "'"
want = {"TYPE": "'POSTGRESQL'", "SERVER": "'localhost'", "PORT": "'0'", "DATABASE": "'zabbix'",
        "USER": "'zabbix'", "PASSWORD": q(pw), "SCHEMA": "''", "ENCRYPTION": "false", "VERIFY_HOST": "false"}
if ex and os.path.isfile(ex):
    t = open(ex).read()
    for k, v in want.items():
        t, n = re.subn(r"^\$DB\['%s'\]\s*=.*?;[ \t]*$" % k, lambda m, k=k, v=v: "$DB['%s'] = %s;" % (k, v), t, flags=re.M)
        if n == 0:
            t = t.replace("<?php", "<?php\n$DB['%s'] = %s;" % (k, v), 1)
    t, n = re.subn(r"^\$ZBX_SERVER_NAME\s*=.*?;[ \t]*$", lambda m: "$ZBX_SERVER_NAME = %s;" % q(name), t, flags=re.M)
    if n == 0:
        t += "\n$ZBX_SERVER_NAME = %s;\n" % q(name)
else:
    t = "<?php\n" + "".join("$DB['%s'] = %s;\n" % kv for kv in want.items()) + \
        "$DB['KEY_FILE'] = '';\n$DB['CERT_FILE'] = '';\n$DB['CA_FILE'] = '';\n" \
        "$DB['CIPHER_LIST'] = '';\n$DB['VAULT'] = '';\n$DB['VAULT_URL'] = '';\n" \
        "$DB['VAULT_PREFIX'] = '';\n$DB['VAULT_DB_PATH'] = '';\n$DB['VAULT_TOKEN'] = '';\n$DB['VAULT_CERT_FILE'] = '';\n" \
        "$DB['VAULT_KEY_FILE'] = '';\n$DB['DOUBLE_IEEE754'] = true;\n$ZBX_SERVER_NAME = %s;\n$IMAGE_FORMAT_DEFAULT = IMAGE_FORMAT_PNG;\n" % q(name)
open(out, "w").write(t)
PY
  chown --reference=/etc/zabbix/web "$WEBCONF" 2>/dev/null || true
  chmod 640 "$WEBCONF"
  restorecon -F "$WEBCONF" 2>/dev/null || true
  ok "$WEBCONF written" "เขียน $WEBCONF แล้ว"
fi

step "Start services" "เริ่มบริการ"
SVCS=(php-fpm nginx zabbix-server)
[[ $WANT_AGENT == 1 ]] && SVCS+=(zabbix-agent)
systemctl enable "${SVCS[@]}" >/dev/null 2>&1
systemctl restart "${SVCS[@]}"

if [[ $MODE == upgrade ]]; then
  step "Waiting for the database upgrade (up to 15 minutes)" "รอ Zabbix อัปเกรดฐานข้อมูล (ไม่เกิน 15 นาที)"
  LOGF=/var/log/zabbix/zabbix_server.log
  for _ in $(seq 1 180); do
    if grep -q "database upgrade fully completed" "$LOGF" 2>/dev/null; then ok "Database upgraded to $ZBX_VERSION" "อัปเกรดฐานข้อมูลเป็น $ZBX_VERSION เสร็จแล้ว"; break; fi
    if ! systemctl is-active --quiet zabbix-server; then warn "zabbix-server stopped. See: tail -n 50 $LOGF" "zabbix-server หยุดทำงาน ดู: tail -n 50 $LOGF"; break; fi
    sleep 5
  done
fi

# ---------- ผ่าน API: เปลี่ยนรหัส Admin และตั้งให้รับ agent ใหม่อัตโนมัติ ----------
ADMIN_STATE=default
if [[ $MODE == install ]] && [[ $WANT_AUTOREG == 1 || -n "$ZBX_ADMIN_NEW" ]]; then
  step "Settings inside Zabbix" "ตั้งค่าใน Zabbix"
  rc=0
  ZNEW="$ZBX_ADMIN_NEW" ZRULES="$WANT_AUTOREG" "$PY" - <<'PY' || rc=$?
import json, os, sys, time, urllib.request
url = "http://127.0.0.1/api_jsonrpc.php"; tok = None
def call(m, p):
    b = {"jsonrpc": "2.0", "method": m, "params": p, "id": 1}; h = {"Content-Type": "application/json-rpc"}
    if tok: h["Authorization"] = "Bearer " + tok
    r = json.load(urllib.request.urlopen(urllib.request.Request(url, json.dumps(b).encode(), h), timeout=30))
    if "error" in r: raise RuntimeError(r["error"].get("data") or r["error"].get("message"))
    return r["result"]
for _ in range(45):
    try: ver = call("apiinfo.version", {}); break
    except Exception: time.sleep(2)
else:
    print("[!] Zabbix API did not answer at %s" % url); sys.exit(1)
new = os.environ.get("ZNEW", ""); used = None
for cand in ([new] if new else []) + ["zabbix"]:
    try: tok = call("user.login", {"username": "Admin", "password": cand}); used = cand; break
    except RuntimeError: pass
if not tok:
    print("[i] Admin password was changed before; kept as it is. If new agents do not show up by themselves, run setup-autoreg.sh"); sys.exit(4)
state = 0
if new and used == "zabbix":
    uid = call("user.get", {"filter": {"username": "Admin"}, "output": ["userid"]})[0]["userid"]
    try:
        call("user.update", {"userid": uid, "passwd": new, "current_passwd": "zabbix"})
        tok = None; tok = call("user.login", {"username": "Admin", "password": new})
        print("[OK] Admin password changed")
    except RuntimeError as e:
        print("[!] Admin password not changed (%s). It is still: zabbix" % e); state = 5
        if not tok: tok = call("user.login", {"username": "Admin", "password": "zabbix"})
elif used == new and new:
    print("[OK] Admin password already set")
RULES = [("Linux", "Linux servers", ["Linux by Zabbix agent active", "Linux by Zabbix agent"]),
         ("Windows", "Windows servers", ["Windows by Zabbix agent active", "Windows by Zabbix agent"])]
for meta, group, tpls in (RULES if os.environ.get("ZRULES") == "1" else []):
    name = "Auto-register %s agents" % meta
    try:
        if call("action.get", {"filter": {"name": [name]}, "output": ["actionid"]}):
            print("[OK] %s already exists" % name); continue
        g = call("hostgroup.get", {"filter": {"name": [group]}, "output": ["groupid"]})
        gid = g[0]["groupid"] if g else call("hostgroup.create", {"name": group})["groupids"][0]
        tid = None
        for tn in tpls:
            r = call("template.get", {"filter": {"host": [tn]}, "output": ["templateid"]})
            if r: tid = r[0]["templateid"]; break
        ops = [{"operationtype": 2}, {"operationtype": 4, "opgroup": [{"groupid": gid}]}]
        if tid: ops.append({"operationtype": 6, "optemplate": [{"templateid": tid}]})
        call("action.create", {"name": name, "eventsource": 2, "status": 0,
             "filter": {"evaltype": 0, "conditions": [{"conditiontype": 24, "operator": 2, "value": meta}]},
             "operations": ops})
        print("[OK] %s -> group '%s'" % (name, group))
    except RuntimeError as e:
        print("[!] %s: %s" % (name, e))
try: call("user.logout", [])
except Exception: pass
sys.exit(state)
PY
  case $rc in
    0) [[ -n "$ZBX_ADMIN_NEW" ]] && ADMIN_STATE=new ;;
    4) ADMIN_STATE=old ;;
    *) ADMIN_STATE=default ;;
  esac
fi
unset ZBX_DB_PASS ZBX_ADMIN_NEW

# ---------- ล็อก IP (ทำท้ายสุด IP เดิมไม่เปลี่ยน) ----------
if [[ $WANT_IP == 1 && $IP_DHCP == 1 ]]; then
  step "Lock IP ${MY_IP}" "ล็อก IP ${MY_IP}"
  CIDR=$(ip -4 -o addr show dev "$NM_DEV" scope global | awk '{print $4; exit}')
  GW=$(ip -4 route show default | awk '{print $3; exit}')
  DNS=$(nmcli -t -f IP4.DNS dev show "$NM_DEV" | cut -d: -f2- | paste -sd' ' -)
  [[ -n "$DNS" ]] || DNS="$GW 8.8.8.8"
  if nmcli con mod "$NM_CON" ipv4.method manual ipv4.addresses "$CIDR" ipv4.gateway "$GW" ipv4.dns "$DNS" && nmcli con up "$NM_CON" >/dev/null; then
    ok "IP fixed at ${CIDR%/*}" "ล็อก IP ไว้ที่ ${CIDR%/*} แล้ว"; IP_DHCP=0
  else
    warn "Could not lock the IP; run lock-ip.sh later" "ล็อก IP ไม่สำเร็จ รัน lock-ip.sh ทีหลังได้"
  fi
fi

# ---------- ตรวจผลสุดท้าย ----------
step "Final check" "ตรวจผลสุดท้าย"
sleep 3
ALL_OK=1
for svc in postgresql-16 "${SVCS[@]}"; do
  if systemctl is-active --quiet "$svc"; then ok "$svc running" "$svc ทำงาน"; else warn "$svc NOT running: journalctl -u $svc -n 30" "$svc ไม่ทำงาน ดู: journalctl -u $svc -n 30"; ALL_OK=0; fi
done
if ss -ltn 2>/dev/null | grep -q ':10051 '; then ok "Zabbix server listens on 10051" "Zabbix server รอรับ agent ที่พอร์ต 10051"; else warn "Nothing listens on 10051 yet: tail -n 30 /var/log/zabbix/zabbix_server.log" "ยังไม่มีอะไรรอที่พอร์ต 10051 ดู: tail -n 30 /var/log/zabbix/zabbix_server.log"; ALL_OK=0; fi
PAGE=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' http://127.0.0.1/ || true)
if [[ "$PAGE" == 200* ]] && ! curl -s http://127.0.0.1/ | grep -q 'setup.php'; then
  ok "Web page answers (login page)" "หน้าเว็บตอบแล้ว (หน้าล็อกอิน)"
else
  warn "Web page: $PAGE" "หน้าเว็บ: $PAGE"; ALL_OK=0
fi

if [[ $MODE == upgrade ]]; then
  cat <<EOF

================ $(t "Upgrade finished" "อัปเกรดเสร็จ") ================
$(t "Open" "เปิด") http://${MY_IP:-<IP>}/  $(t "and log in as before (same Admin password)." "แล้วล็อกอินเหมือนเดิม (รหัส Admin เดิม)")
$(t "Press Ctrl+F5 once if the page looks broken (old files in the browser cache)." "ถ้าหน้าเว็บดูเพี้ยน กด Ctrl+F5 หนึ่งครั้ง (เบราว์เซอร์จำไฟล์เก่าไว้)")
$(t "Backup:" "ไฟล์สำรอง:") $BK
$(t "Next: run the agent install command again on each machine so the agents become $ZBX_VERSION too." "ต่อไป: รันคำสั่งติดตั้ง agent ซ้ำบนแต่ละเครื่อง เพื่อให้ agent เป็น $ZBX_VERSION ด้วย")
==================================================
EOF
  exit 0
fi

case $ADMIN_STATE in
  new) ADM_EN="the new password you just set";     ADM_TH="รหัสใหม่ที่เพิ่งตั้ง" ;;
  old) ADM_EN="the password you set before";       ADM_TH="รหัสเดิมที่เคยตั้งไว้" ;;
  *)   ADM_EN="zabbix  <- everyone knows it, change it now: User settings > Profile"; ADM_TH="zabbix  <- ใครๆ ก็รู้ เปลี่ยนเลยที่ User settings > Profile" ;;
esac
if [[ $WANT_AUTOREG == 1 ]]; then
  REG_EN="Machines that get an agent add themselves to Zabbix automatically."; REG_TH="เครื่องที่ลง agent จะเพิ่มตัวเองเข้า Zabbix อัตโนมัติ"
else
  REG_EN="Add each machine by hand: Data collection > Hosts > Create host"; REG_TH="ต้องเพิ่มแต่ละเครื่องเองที่ Data collection > Hosts > Create host"
fi
if [[ $IP_DHCP == 1 ]]; then
  LOCK_CMD='sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/oxrex56-art/bdokit/main/monitoring-install/lock-ip.sh)"'
  REG_EN+=$'\n'"This IP comes from DHCP and may change after a restart. To keep it, run:"$'\n  '"$LOCK_CMD"
  REG_TH+=$'\n'"IP นี้มาจาก DHCP อาจเปลี่ยนหลังรีสตาร์ท ถ้าจะให้คงที่ ให้รัน:"$'\n  '"$LOCK_CMD"
fi
if (( TH )); then cat <<EOF

================ ติดตั้งเสร็จ ================
$( (( ALL_OK )) && echo "ทุกอย่างทำงานครบ" || echo "มีบางรายการขึ้น [!] ด้านบน ถ่ายภาพส่งมาได้")
เปิดเบราว์เซอร์ไปที่   http://${MY_IP:-<IP เครื่องนี้>}/
ไม่ต้องกรอกหน้าตั้งค่าแล้ว จะเข้าหน้าล็อกอินเลย
  Username : Admin   (A ตัวใหญ่)
  Password : ${ADM_TH}
IP ของ Zabbix server นี้คือ ${MY_IP:-?}  ใช้ตอนสคริปต์ agent ถาม "Zabbix server IP"
${REG_TH}
รหัสฐานข้อมูล (ไม่ต้องใช้ในเว็บ) เก็บไว้ที่ ${DB_PW_FILE}
==============================================
EOF
else cat <<EOF

================ Install finished ================
$( (( ALL_OK )) && echo "Everything is running." || echo "Some lines above show [!]; send a screenshot.")
Open   http://${MY_IP:-<this machine's IP>}/   in a browser.
No setup pages to fill in; it goes straight to the login page.
  Username : Admin   (capital A)
  Password : ${ADM_EN}
This Zabbix server's IP is ${MY_IP:-?}  (type it when an agent script asks for "Zabbix server IP")
${REG_EN}
Database password (not needed in the web page) is in ${DB_PW_FILE}
==================================================
EOF
fi
