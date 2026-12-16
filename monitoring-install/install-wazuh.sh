#!/usr/bin/env bash
# =====================================================================
# ติดตั้ง Wazuh แบบ all-in-one (Manager + Indexer + Dashboard) บนเครื่องเดียว
# ใช้ตัวติดตั้งทางการของ Wazuh (Installation Assistant) เวอร์ชัน 4.14
# ทดสอบแนวคิดสำหรับ Oracle Linux 8 / RHEL 8 / Ubuntu
#
# วิธีใช้ (รันด้วย root หรือ sudo):
#   sudo bash install-wazuh.sh
#
# ตัวเลือก (ตั้งผ่านตัวแปรสภาพแวดล้อม):
#   WAZUH_VERSION=4.14      เปลี่ยนสายเวอร์ชัน (ค่าเริ่มต้น 4.14)
#   WAZUH_IGNORE_CHECK=1    ข้ามการตรวจ OS ของตัวติดตั้ง (ใช้กับ Oracle Linux)
#                           ใส่ -E เมื่อใช้ sudo:  sudo -E bash install-wazuh.sh
#   SKIP_RESOURCE_CHECK=1   ข้ามการเช็ก CPU/RAM/ดิสก์ (ไม่แนะนำ)
# =====================================================================
set -euo pipefail

WAZUH_VERSION="${WAZUH_VERSION:-4.14}"
WORKDIR="${WORKDIR:-/root/wazuh-install}"
step() { printf '\n==> %s\n' "$*"; }
warn() { printf '!! %s\n' "$*" >&2; }

[[ $EUID -eq 0 ]] || { echo "ต้องรันด้วย root หรือ sudo"; exit 1; }

. /etc/os-release
echo "ระบบ: ${PRETTY_NAME:-unknown}  สถาปัตยกรรม: $(uname -m)"

case "$(uname -m)" in
  x86_64|aarch64) ;;
  *) echo "ต้องเป็น 64-bit (x86_64 หรือ aarch64)"; exit 1 ;;
esac

# ---------- ตรวจทรัพยากรขั้นต่ำ (1-25 agents: 4 vCPU, 8 GiB RAM, 50 GB) ----------
if [[ "${SKIP_RESOURCE_CHECK:-0}" != "1" ]]; then
  step "ตรวจทรัพยากรเครื่อง"
  CPUS=$(nproc)
  MEM_GB=$(awk '/MemTotal/ {printf "%d", $2/1024/1024 + 0.5}' /proc/meminfo)
  FREE_GB=$(df -BG --output=avail /var 2>/dev/null | tail -1 | tr -dc '0-9')
  echo "CPU: ${CPUS} คอร์ | RAM: ~${MEM_GB} GiB | ที่ว่างบน /var: ${FREE_GB:-?} GB"
  FAIL=0
  (( CPUS >= 4 ))   || { warn "CPU น้อยกว่า 4 คอร์"; FAIL=1; }
  (( MEM_GB >= 8 )) || { warn "RAM น้อยกว่า 8 GiB (Indexer อาจไม่ขึ้น)"; FAIL=1; }
  [[ -z "${FREE_GB:-}" ]] || (( FREE_GB >= 50 )) || { warn "พื้นที่ว่างน้อยกว่า 50 GB"; FAIL=1; }
  if (( FAIL )); then
    warn "ทรัพยากรไม่ถึงเกณฑ์ที่ Wazuh แนะนำ  (ตั้ง SKIP_RESOURCE_CHECK=1 เพื่อฝืนทำต่อ)"
    exit 1
  fi
fi

# ---------- เครื่องมือที่จำเป็น ----------
step "ตรวจ/ติดตั้ง curl และ tar"
if command -v dnf >/dev/null;   then dnf install -y curl tar
elif command -v yum >/dev/null; then yum install -y curl tar
elif command -v apt-get >/dev/null; then apt-get update -y && apt-get install -y curl tar
else echo "ไม่พบตัวจัดการแพ็กเกจที่รองรับ"; exit 1; fi

# ---------- ดาวน์โหลดตัวติดตั้งทางการ ----------
mkdir -p "$WORKDIR"; cd "$WORKDIR"
step "ดาวน์โหลด wazuh-install.sh (สาย ${WAZUH_VERSION})"
curl -fsSL -o wazuh-install.sh "https://packages.wazuh.com/${WAZUH_VERSION}/wazuh-install.sh"
bash -n wazuh-install.sh   # ตรวจว่าไฟล์ที่ได้เป็นสคริปต์สมบูรณ์

# ---------- เปิดพอร์ตบน firewalld (ถ้าทำงานอยู่) ----------
# 443 = Dashboard, 1514 = agent events, 1515 = agent enrollment, 55000 = Wazuh API
if systemctl is-active --quiet firewalld 2>/dev/null; then
  step "เปิดพอร์ต Wazuh บน firewalld"
  firewall-cmd --permanent --add-port={443/tcp,1514/tcp,1515/tcp,55000/tcp}
  firewall-cmd --reload
else
  echo "firewalld ไม่ได้ทำงาน ข้ามการเปิดพอร์ต (ถ้ามี firewall อื่น ให้เปิด 443, 1514, 1515, 55000 เอง)"
fi

# ---------- ติดตั้ง ----------
ARGS=(-a)
if [[ "${WAZUH_IGNORE_CHECK:-0}" == "1" ]]; then
  ARGS+=(-i)
  warn "ข้ามการตรวจ OS ของ Wazuh (-i): Oracle Linux ไม่อยู่ในรายการ OS ที่ Wazuh รองรับอย่างเป็นทางการ"
fi

step "เริ่มติดตั้ง all-in-one (ใช้เวลาประมาณ 10-20 นาที)"
echo "คำสั่ง: bash wazuh-install.sh ${ARGS[*]}"
set +e
bash ./wazuh-install.sh "${ARGS[@]}" 2>&1 | tee "$WORKDIR/install.log"
RC=${PIPESTATUS[0]}
set -e

if (( RC != 0 )); then
  echo
  warn "ติดตั้งไม่สำเร็จ (exit $RC)  ดูรายละเอียดที่ $WORKDIR/install.log และ /var/log/wazuh-install.log"
  if grep -qi "not.*supported\|unsupported\|operating system" "$WORKDIR/install.log"; then
    warn "ตัวติดตั้งปฏิเสธ OS นี้ ลองใหม่ด้วย:  sudo WAZUH_IGNORE_CHECK=1 bash install-wazuh.sh"
  fi
  exit "$RC"
fi

IP=$(hostname -I 2>/dev/null | awk '{print $1}')
cat <<EOF

================ ติดตั้ง Wazuh เสร็จ ================
เปิดเบราว์เซอร์ไปที่  https://${IP:-<IP เครื่อง>}/   (ใบรับรองเป็น self-signed จะมีคำเตือน กด Advanced แล้วไปต่อ)
username/password ของ admin ถูกพิมพ์ไว้ในสรุปด้านบนของตัวติดตั้งแล้ว  ให้จดเก็บไว้
ดูรหัสผ่านย้อนหลัง (รันในโฟลเดอร์ $WORKDIR):
  sudo tar -O -xvf wazuh-install-files.tar wazuh-install-files/wazuh-passwords.txt

ตรวจสถานะบริการ:
  systemctl status wazuh-manager wazuh-indexer wazuh-dashboard
=====================================================
EOF
