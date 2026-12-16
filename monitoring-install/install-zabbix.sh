#!/usr/bin/env bash
# =====================================================================
# ติดตั้ง Zabbix 6.4 + PostgreSQL 16 + Nginx บน Oracle Linux 8.x
# สร้างจากคู่มือ "20240731_Zabbix_Install_Server_Zabbix.docx"
#
# วิธีใช้ (รันด้วย root บนเซิร์ฟเวอร์ปลายทาง):
#   export ZBX_DB_PASS='รหัสผ่านฐานข้อมูลที่คุณตั้งเอง'
#   export ZBX_SERVER_NAME='zabbix-myhr.com'     # ไม่ใส่ก็ได้ (ค่าเริ่มต้นตามคู่มือ)
#   bash install-zabbix.sh
#
# หลังสคริปต์เสร็จ ให้เปิด http://<IP เซิร์ฟเวอร์>/ ทำ wizard ในเว็บต่อ
# (ดูขั้นตอนท้ายสคริปต์)
# =====================================================================
set -euo pipefail

# ---------- ตรวจก่อนเริ่ม ----------
[[ $EUID -eq 0 ]] || { echo "ต้องรันด้วย root"; exit 1; }
# ถ้ายังไม่ได้ตั้ง ZBX_DB_PASS และรันบนเทอร์มินัลจริง ให้ถามรหัสผ่านแบบไม่แสดงตัวอักษร
if [[ -z "${ZBX_DB_PASS:-}" && -t 0 ]]; then
  read -rsp "Set the Zabbix database password (min 10 chars): " ZBX_DB_PASS; echo
  read -rsp "Type it again: " _ZBX_PW2; echo
  [[ "$ZBX_DB_PASS" == "$_ZBX_PW2" ]] || { echo "Passwords do not match"; exit 1; }
  (( ${#ZBX_DB_PASS} >= 10 )) || { echo "Password too short (min 10 chars)"; exit 1; }
  unset _ZBX_PW2
fi
[[ -n "${ZBX_DB_PASS:-}" ]] || { echo "ตั้งค่า ZBX_DB_PASS ก่อน (export ZBX_DB_PASS='...')"; exit 1; }
command -v dnf >/dev/null || { echo "สคริปต์นี้ใช้กับ Oracle Linux / RHEL 8 (ต้องมี dnf)"; exit 1; }
. /etc/os-release
[[ "${VERSION_ID%%.*}" == "8" ]] || { echo "คู่มือนี้สำหรับ EL 8 แต่เครื่องนี้คือ $PRETTY_NAME"; exit 1; }

ZBX_SERVER_NAME="${ZBX_SERVER_NAME:-zabbix-myhr.com}"
ZBX_REPO_URL="https://repo.zabbix.com/zabbix/6.4/rhel/8/x86_64/zabbix-release-6.4-1.el8.noarch.rpm"
PGDG_URL="https://download.postgresql.org/pub/repos/yum/reporpms/EL-8-x86_64/pgdg-redhat-repo-latest.noarch.rpm"

step() { printf '\n==> %s\n' "$*"; }

# =====================================================================
# 1) PostgreSQL 16
# =====================================================================
step "ข้อมูลเครื่อง"
uname -a
cat /etc/os-release | head -3

step "เพิ่ม repo PostgreSQL (PGDG)"
dnf install -y "$PGDG_URL"

step "ปิด module postgresql ที่มากับระบบ"
dnf -qy module disable postgresql

step "ติดตั้ง postgresql16-server"
dnf install -y postgresql16-server

step "initdb (ข้ามถ้าเคยทำแล้ว)"
if [[ ! -f /var/lib/pgsql/16/data/PG_VERSION ]]; then
  /usr/pgsql-16/bin/postgresql-16-setup initdb
else
  echo "พบ data directory แล้ว ข้าม initdb"
fi

step "enable + start postgresql-16"
systemctl enable postgresql-16
systemctl start postgresql-16
systemctl --no-pager status postgresql-16.service | head -8
psql --version

# =====================================================================
# 2) Zabbix
# =====================================================================
step "เพิ่ม repo Zabbix 6.4 และ clear cache"
rpm -Uvh "$ZBX_REPO_URL" || true   # rpm คืน error ถ้าติดตั้งอยู่แล้ว
dnf clean all

step "ติดตั้งแพ็กเกจ Zabbix"
dnf install -y zabbix-server-pgsql zabbix-web-pgsql zabbix-nginx-conf \
  zabbix-sql-scripts zabbix-selinux-policy zabbix-agent

step "สร้าง user และ database zabbix บน PostgreSQL"
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='zabbix'" | grep -q 1; then
  # ส่งรหัสผ่านผ่านตัวแปร psql เพื่อไม่ให้ติดปัญหาอักขระพิเศษ
  sudo -u postgres psql -v pw="$ZBX_DB_PASS" -f - <<'SQL'
CREATE ROLE zabbix LOGIN PASSWORD :'pw';
SQL
else
  echo "มี role zabbix อยู่แล้ว ข้าม"
fi
if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='zabbix'" | grep -q 1; then
  sudo -u postgres createdb -O zabbix zabbix
  step "Import schema (ใช้เวลาสักครู่)"
  zcat /usr/share/zabbix-sql-scripts/postgresql/server.sql.gz | sudo -u zabbix psql zabbix
else
  echo "มี database zabbix อยู่แล้ว ข้ามการสร้างและ import (กันข้อมูลซ้ำ)"
fi

step "ตั้ง DBPassword ใน /etc/zabbix/zabbix_server.conf"
sed -i '/^DBPassword=/d' /etc/zabbix/zabbix_server.conf
printf 'DBPassword=%s\n' "$ZBX_DB_PASS" >> /etc/zabbix/zabbix_server.conf

# =====================================================================
# 3) Nginx: Zabbix ใช้พอร์ต 80, nginx default ย้ายไป 8080
# =====================================================================
step "แก้ /etc/nginx/conf.d/zabbix.conf (listen 80, server_name)"
ZCONF=/etc/nginx/conf.d/zabbix.conf
cp -n "$ZCONF" "$ZCONF.orig"
sed -i -E "s/^[[:space:]]*#?[[:space:]]*listen[[:space:]]+[0-9]+;/        listen          80;/" "$ZCONF"
sed -i -E "s/^[[:space:]]*#?[[:space:]]*server_name[[:space:]]+[^;]+;/        server_name     ${ZBX_SERVER_NAME};/" "$ZCONF"
grep -nE '^\s*(listen|server_name)' "$ZCONF"

step "ย้าย nginx default ไปพอร์ต 8080 (/etc/nginx/nginx.conf)"
cp -n /etc/nginx/nginx.conf /etc/nginx/nginx.conf.orig
sed -i -E 's/^([[:space:]]*listen[[:space:]]+)80 default_server;/\18080 default_server;/' /etc/nginx/nginx.conf
sed -i -E 's/^([[:space:]]*listen[[:space:]]+\[::\]:)80 default_server;/\18080 default_server;/' /etc/nginx/nginx.conf
grep -nE '^\s*listen' /etc/nginx/nginx.conf

# SELinux: อนุญาตให้ nginx ใช้พอร์ต 8080 (ส่วนที่คู่มืออ้างถึง) และให้ PHP ต่อ DB ผ่าน TCP
if command -v getenforce >/dev/null && [[ "$(getenforce)" == "Enforcing" ]]; then
  step "ตั้งค่า SELinux"
  dnf install -y policycoreutils-python-utils
  if ! semanage port -l | grep -E '^http_port_t' | grep -qw 8080; then
    semanage port -a -t http_port_t -p tcp 8080 2>/dev/null || semanage port -m -t http_port_t -p tcp 8080
  fi
  setsebool -P httpd_can_network_connect_db on
fi

# =====================================================================
# 4) Firewall
# =====================================================================
if systemctl is-active --quiet firewalld; then
  step "เปิดพอร์ตบน firewalld"
  firewall-cmd --add-service={http,https} --permanent
  firewall-cmd --add-port={10051/tcp,10050/tcp} --permanent
  firewall-cmd --reload
  firewall-cmd --list-services
  firewall-cmd --list-ports
else
  echo "firewalld ไม่ได้ทำงาน ข้ามการเปิดพอร์ต (ตรวจเองถ้ามี firewall อื่น)"
fi

# =====================================================================
# 5) (ถ้ามีไฟล์แล้ว) ตั้งรหัสผ่านใน zabbix.conf.php ให้ตรงกับ DB
#    ปกติไฟล์นี้จะถูกสร้างตอนจบ wizard ในเว็บ ดังนั้นตอนนี้มักยังไม่มี
# =====================================================================
WEBCONF=/etc/zabbix/web/zabbix.conf.php
if [[ -f "$WEBCONF" ]]; then
  step "อัปเดตรหัสผ่านใน $WEBCONF"
  # escape \ และ ' สำหรับสตริง PHP แล้วส่งผ่าน ENVIRON ให้ awk (ไม่ผ่านการตีความของ sed)
  PHP_PW=${ZBX_DB_PASS//\\/\\\\}
  PHP_PW=${PHP_PW//\'/\\\'}
  PHP_PW="$PHP_PW" awk '
    /^\$DB\[.PASSWORD.\]/ { print "$DB[\047PASSWORD\047]     = \047" ENVIRON["PHP_PW"] "\047;"; next }
    { print }' "$WEBCONF" > "$WEBCONF.tmp"
  cat "$WEBCONF.tmp" > "$WEBCONF" && rm -f "$WEBCONF.tmp"
fi

# =====================================================================
# 6) Restart + enable
# =====================================================================
step "restart และ enable service"
systemctl restart zabbix-server zabbix-agent nginx php-fpm
systemctl enable zabbix-server zabbix-agent nginx php-fpm
systemctl --no-pager is-active zabbix-server zabbix-agent nginx php-fpm postgresql-16

IP=$(hostname -I 2>/dev/null | awk '{print $1}')
cat <<EOF

================ เสร็จส่วนติดตั้ง ================
เปิดเบราว์เซอร์ไปที่ http://${IP:-<IP เซิร์ฟเวอร์>}/ แล้วทำตาม wizard:
  1. Welcome -> Next step
  2. Check of pre-requisites -> ตรวจว่า OK ทั้งหมด -> Next step
  3. Configure DB connection: PostgreSQL / localhost / port 0 / database zabbix /
     user zabbix / password = ค่าที่คุณตั้งใน ZBX_DB_PASS
  4. Settings: ตั้งชื่อ server และ Time zone = Asia/Bangkok
  5. Pre-installation summary -> Next step -> Finish
  6. Login ครั้งแรก: Admin / zabbix  (เปลี่ยนรหัสผ่านทันที!)
  7. ให้ server รับ agent ใหม่อัตโนมัติ (รันครั้งเดียว):
     sudo bash -c "\$(curl -fsSL https://raw.githubusercontent.com/oxrex56-art/bdokit/main/monitoring-install/setup-autoreg.sh)"
==================================================
EOF
