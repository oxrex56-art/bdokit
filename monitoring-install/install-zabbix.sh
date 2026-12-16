#!/usr/bin/env bash
# =====================================================================
# ติดตั้ง Zabbix 8.0 LTS + PostgreSQL 16 + Nginx บน Oracle Linux 8.x
# (ปรับจากคู่มือ "20240731_Zabbix_Install_Server_Zabbix.docx" ที่ใช้ 6.4)
#
# วิธีใช้ (รันด้วย root หรือ sudo บนเครื่องที่จะเป็น Zabbix server):
#   sudo bash install-zabbix.sh
#   สคริปต์จะถามรหัสผ่านฐานข้อมูล พร้อมคำอธิบายว่าต้องใส่อะไร
#
# ตัวเลือก:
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

# ---------- รหัสผ่านฐานข้อมูล (เฉพาะติดตั้งใหม่ / ติดตั้งซ้ำ) ----------
if [[ $MODE == install && -z "${ZBX_DB_PASS:-}" ]]; then
  [[ -t 0 ]] || die "Set ZBX_DB_PASS first (no terminal to ask on)" "ตั้งค่า ZBX_DB_PASS ก่อน (ไม่มีหน้าจอให้ถาม)"
  explain \
"Database password: make up a NEW password now (it is not your root password).
- The script uses it to create the Zabbix database.
- You type it again later in the web setup, step \"Configure DB connection\",
  in the Password box. Write it down.
- At least 10 characters. Nothing appears on screen while you type; that is normal.
- If Zabbix was installed here before, this becomes the database's new password." \
"รหัสผ่านฐานข้อมูล: ให้ตั้งรหัสใหม่ขึ้นมาเองตอนนี้ (ไม่ใช่รหัส root ของเครื่อง)
- สคริปต์ใช้รหัสนี้สร้างฐานข้อมูลของ Zabbix
- ต้องใส่รหัสนี้อีกครั้งตอนตั้งค่าในหน้าเว็บ ขั้น \"Configure DB connection\"
  ช่อง Password จดเก็บไว้
- ยาวอย่างน้อย 10 ตัวอักษร ตอนพิมพ์จะไม่เห็นตัวอักษรขึ้นบนจอ เป็นเรื่องปกติ
- ถ้าเครื่องนี้เคยลง Zabbix มาก่อน รหัสนี้จะกลายเป็นรหัสใหม่ของฐานข้อมูล"
  while true; do
    read -rsp "$(t "Database password: " "รหัสผ่านฐานข้อมูล: ")" ZBX_DB_PASS; echo
    read -rsp "$(t "Type it again: " "พิมพ์ซ้ำอีกครั้ง: ")" _PW2; echo
    if [[ "$ZBX_DB_PASS" != "$_PW2" ]]; then warn "Passwords do not match, try again" "รหัสสองครั้งไม่ตรงกัน ลองใหม่"
    elif (( ${#ZBX_DB_PASS} < 10 )); then warn "Too short (min 10 characters), try again" "สั้นเกินไป (อย่างน้อย 10 ตัว) ลองใหม่"
    else break; fi
  done
  unset _PW2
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
  dnf install -y zabbix-server-pgsql zabbix-web-pgsql zabbix-nginx-conf \
    zabbix-sql-scripts zabbix-selinux-policy zabbix-agent

  step "Database user and database 'zabbix'" "สร้าง user และ database zabbix"
  if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='zabbix'" | grep -q 1; then
    sudo -u postgres psql -v pw="$ZBX_DB_PASS" -f - <<'SQL'
CREATE ROLE zabbix LOGIN PASSWORD :'pw';
SQL
  else
    # มี role อยู่แล้ว: ตั้งรหัสให้ตรงกับที่เพิ่งพิมพ์ (ใช้แก้กรณีลืมรหัสฐานข้อมูลได้ด้วย)
    sudo -u postgres psql -v pw="$ZBX_DB_PASS" -f - <<'SQL'
ALTER ROLE zabbix PASSWORD :'pw';
SQL
    echo "$(t "User zabbix exists; its password was set to the one you typed" "มี user zabbix อยู่แล้ว ตั้งรหัสเป็นค่าที่เพิ่งพิมพ์")"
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

if command -v getenforce >/dev/null && [[ "$(getenforce)" == "Enforcing" ]]; then
  step "SELinux" "ตั้งค่า SELinux"
  dnf install -y policycoreutils-python-utils
  if ! semanage port -l | grep -E '^http_port_t' | grep -qw 8080; then
    semanage port -a -t http_port_t -p tcp 8080 2>/dev/null || semanage port -m -t http_port_t -p tcp 8080
  fi
  setsebool -P httpd_can_network_connect_db on
fi

if systemctl is-active --quiet firewalld; then
  step "Firewall: open 80, 443, 10050, 10051" "Firewall: เปิดพอร์ต 80, 443, 10050, 10051"
  firewall-cmd --add-service={http,https} --permanent
  firewall-cmd --add-port={10051/tcp,10050/tcp} --permanent
  firewall-cmd --reload
fi

# ถ้ามีไฟล์ตั้งค่าเว็บแล้ว (เคยทำ wizard) ให้รหัสฐานข้อมูลในไฟล์ตรงกับรหัสใหม่
WEBCONF=/etc/zabbix/web/zabbix.conf.php
if [[ $MODE == install && -f "$WEBCONF" ]]; then
  PHP_PW=${ZBX_DB_PASS//\\/\\\\}
  PHP_PW=${PHP_PW//\'/\\\'}
  PHP_PW="$PHP_PW" awk '
    /^\$DB\[.PASSWORD.\]/ { print "$DB[\047PASSWORD\047]     = \047" ENVIRON["PHP_PW"] "\047;"; next }
    { print }' "$WEBCONF" > "$WEBCONF.tmp"
  cat "$WEBCONF.tmp" > "$WEBCONF" && rm -f "$WEBCONF.tmp"
fi
unset ZBX_DB_PASS PHP_PW

step "Start services" "เริ่มบริการ"
systemctl enable zabbix-server zabbix-agent nginx php-fpm
systemctl restart zabbix-server zabbix-agent nginx php-fpm
systemctl --no-pager is-active zabbix-server zabbix-agent nginx php-fpm postgresql-16 || true

if [[ $MODE == upgrade ]]; then
  step "Waiting for the database upgrade (up to 15 minutes)" "รอ Zabbix อัปเกรดฐานข้อมูล (ไม่เกิน 15 นาที)"
  LOGF=/var/log/zabbix/zabbix_server.log
  for _ in $(seq 1 180); do
    if grep -q "database upgrade fully completed" "$LOGF" 2>/dev/null; then ok "Database upgraded to $ZBX_VERSION" "อัปเกรดฐานข้อมูลเป็น $ZBX_VERSION เสร็จแล้ว"; break; fi
    if ! systemctl is-active --quiet zabbix-server; then warn "zabbix-server stopped. See: tail -n 50 $LOGF" "zabbix-server หยุดทำงาน ดู: tail -n 50 $LOGF"; break; fi
    sleep 5
  done
  grep -E "database upgrade|current database version" "$LOGF" 2>/dev/null | tail -n 3 || true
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

if (( TH )); then cat <<EOF

================ เสร็จส่วนติดตั้ง ================
เปิดเบราว์เซอร์ไปที่ http://${MY_IP:-<IP เครื่องนี้>}/ แล้วทำตามหน้าตั้งค่า:
  1. Welcome -> Next step
  2. Check of pre-requisites -> ทุกบรรทัดต้องเป็น OK -> Next step
  3. Configure DB connection:
       Database type = PostgreSQL, Database host = localhost, Port = 0
       Database name = zabbix, User = zabbix
       Password = รหัสฐานข้อมูลที่เพิ่งตั้งตอนต้นสคริปต์
  4. Settings: Zabbix server name = ชื่ออะไรก็ได้ (เช่น myHR)
       Default time zone = (UTC+07:00) Asia/Bangkok
  5. Pre-installation summary -> Next step -> Finish
  6. ล็อกอินครั้งแรก: Username = Admin (A ตัวใหญ่)  Password = zabbix
     แล้วเปลี่ยนรหัสทันทีที่ User settings > Profile > Change password
     รหัส Admin นี้แหละ ที่สคริปต์ติดตั้ง agent จะถาม เพื่อเพิ่มเครื่องเข้า Zabbix ให้อัตโนมัติ
IP ของ Zabbix server นี้คือ ${MY_IP:-?}  (เลขนี้ใช้ตอนสคริปต์ agent ถาม "Zabbix server IP")
==================================================
EOF
else cat <<EOF

================ Install finished ================
Open http://${MY_IP:-<this machine's IP>}/ in a browser and follow the setup pages:
  1. Welcome -> Next step
  2. Check of pre-requisites -> every line must be OK -> Next step
  3. Configure DB connection:
       Database type = PostgreSQL, Database host = localhost, Port = 0
       Database name = zabbix, User = zabbix
       Password = the database password you set at the start of this script
  4. Settings: Zabbix server name = any name (for example myHR)
       Default time zone = (UTC+07:00) Asia/Bangkok
  5. Pre-installation summary -> Next step -> Finish
  6. First login: Username = Admin (capital A)  Password = zabbix
     Change it right away: User settings > Profile > Change password
     The agent install scripts ask for this Admin password to add machines automatically.
This Zabbix server's IP is ${MY_IP:-?}  (type it when an agent script asks for "Zabbix server IP")
==================================================
EOF
fi
