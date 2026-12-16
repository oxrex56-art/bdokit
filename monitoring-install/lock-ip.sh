#!/usr/bin/env bash
# lock-ip.sh - keep this Linux machine on the IP it has now.
# Detects the network card, current IP, gateway and DNS by itself, shows
# them, asks once, then switches the connection from DHCP to a fixed IP.
#
#   sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/oxrex56-art/bdokit/main/monitoring-install/lock-ip.sh)"
#   sudo bash lock-ip.sh -y        # no question
set -euo pipefail

YES=0; [ "${1:-}" = "-y" ] && YES=1
die() { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }
ok()  { printf '\033[1;32m[OK]\033[0m %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || die "Run with sudo"
command -v nmcli >/dev/null 2>&1 || die "nmcli not found (NetworkManager is required)"

ROUTE=$(ip -4 route show default | head -1)
[ -n "$ROUTE" ] || die "No default route: this machine has no gateway yet"
GW=$(awk '{print $3}' <<<"$ROUTE")
DEV=$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$ROUTE")
CIDR=$(ip -4 -o addr show dev "$DEV" scope global | awk '{print $4; exit}')
[ -n "$CIDR" ] || die "No IPv4 address on $DEV"
CON=$(nmcli -t -f NAME,DEVICE con show --active | awk -F: -v d="$DEV" '$NF==d{sub(":" d "$",""); print; exit}')
[ -n "$CON" ] || die "No active NetworkManager connection for $DEV"
DNS=$(nmcli -t -f IP4.DNS dev show "$DEV" | cut -d: -f2- | paste -sd' ' -)
[ -n "$DNS" ] || DNS="$GW 8.8.8.8"
METHOD=$(nmcli -g ipv4.method con show "$CON")

echo
echo "  Connection : $CON ($DEV)"
echo "  IP address : $CIDR"
echo "  Gateway    : $GW"
echo "  DNS        : $DNS"
echo "  Now        : $METHOD"
echo

if [ "$METHOD" = "manual" ]; then
  ok "Already fixed (manual). Nothing to change."
  exit 0
fi

if [ $YES -eq 0 ]; then
  [ -t 0 ] || die "No terminal to ask on; run again with -y"
  if [ "${TERM:-}" != linux ] && locale charmap 2>/dev/null | grep -qi '^utf-\?8$' && [ "${KIT_LANG:-th}" = th ]; then
    printf '\033[1;33m  ┌─ ต้องใส่อะไร\n  │ ปกติเครื่องได้ IP จาก DHCP ซึ่งอาจเปลี่ยนเลขได้หลังรีสตาร์ท ทำให้ agent หา server ไม่เจอ\n  │ ถ้าตอบ y เครื่องนี้จะใช้ IP %s ตามด้านบนตลอดไป (ค่าอื่นๆ เหมือนเดิม)\n  │ ควรทำบนเครื่อง server (Zabbix/Wazuh) พิมพ์ y แล้วกด Enter หรือกด Enter เฉยๆ เพื่อยกเลิก\n  └─\033[0m\n' "${CIDR%/*}"
  else
    printf '\033[1;33m  ┌─ What to type\n  │ This machine gets its IP from DHCP, which can change after a restart, and then\n  │ agents cannot find the server. Type y to keep %s (shown above) for good.\n  │ Do this on the server machines (Zabbix/Wazuh). Press Enter alone to cancel.\n  └─\033[0m\n' "${CIDR%/*}"
  fi
  read -r -p "Keep this machine on ${CIDR%/*} permanently? [y/N] " a
  case "$a" in y|Y|yes|YES) ;; *) echo "Nothing changed."; exit 0 ;; esac
fi

nmcli con mod "$CON" ipv4.method manual ipv4.addresses "$CIDR" ipv4.gateway "$GW" ipv4.dns "$DNS"
nmcli con up "$CON" >/dev/null
sleep 2
if ip -4 -o addr show dev "$DEV" | grep -q "${CIDR%/*}/"; then
  ok "Locked: ${CIDR%/*} (fixed). Reserve this IP on your router too, so it is never handed to another device."
else
  die "The address did not come back as expected. Check with: ip a"
fi
