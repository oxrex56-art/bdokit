#!/usr/bin/env bash
# install-agents-linux.sh
# Installs Zabbix agent2 (6.4) and/or Wazuh agent (4.14) on a Linux host
# and points them at your monitoring servers.
#
# Supports: RHEL family 8/9 (Oracle Linux, Rocky, Alma, RHEL, CentOS Stream)
#           Debian 11/12, Ubuntu 20.04/22.04/24.04
#
# Usage (as root / via sudo):
#   sudo bash install-agents-linux.sh                       # interactive menu
#   sudo bash install-agents-linux.sh -z 10.10.10.133 -w 10.10.10.133 -t both
#   -t zabbix | wazuh | both    -n AGENT_NAME (default: hostname)
#
# The agent version must not be newer than the server, so versions are pinned:
#   ZBX_VERSION (default 6.4)   WAZUH_VERSION (default 4.14)

set -euo pipefail

ZBX_VERSION="${ZBX_VERSION:-6.4}"
WAZUH_VERSION="${WAZUH_VERSION:-4.14}"
SAFE='^[A-Za-z0-9._-]+$'
LOG="/var/log/install-agents-linux-$(date +%Y%m%d-%H%M%S).log"

ZBX_SERVER=""; WAZUH_MANAGER=""; AGENT_NAME="$(hostname -s 2>/dev/null || hostname)"; TARGET=""

say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m[OK]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run as root: sudo bash $0"
exec > >(tee -a "$LOG") 2>&1

while getopts "z:w:t:n:h" o; do
  case "$o" in
    z) ZBX_SERVER="$OPTARG" ;;
    w) WAZUH_MANAGER="$OPTARG" ;;
    t) TARGET="$OPTARG" ;;
    n) AGENT_NAME="$OPTARG" ;;
    *) sed -n '2,16p' "$0"; exit 0 ;;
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
[ -n "$FAMILY" ] || die "Unsupported distribution: $OSID"
PM=""
if [ "$FAMILY" = rpm ]; then
  if command -v dnf >/dev/null 2>&1; then PM=dnf; elif command -v yum >/dev/null 2>&1; then PM=yum; else die "dnf/yum not found"; fi
fi
ARCH="$(uname -m)"
say "Detected: ${PRETTY_NAME:-$OSID $OSVER} ($ARCH, $FAMILY)"

# ---------- helpers ----------
valid() { [[ "$1" =~ $SAFE ]]; }

ask() { # ask VAR "prompt" [default]
  local __var="$1" __p="$2" __d="${3:-}" __v
  while true; do
    if [ -n "$__d" ]; then read -r -p "$__p [$__d]: " __v || true; __v="${__v:-$__d}"
    else read -r -p "$__p: " __v || true; fi
    if [ -n "$__v" ] && valid "$__v"; then printf -v "$__var" '%s' "$__v"; return; fi
    warn "Letters, digits, . _ - only. Try again."
  done
}

tcp_test() { # tcp_test host port label
  if timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; then ok "$3: $1:$2 reachable"
  else warn "$3: cannot reach $1:$2 (agent will keep retrying; check firewall / server)"; fi
}

fw_open_zabbix() {
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=${ZBX_SERVER} port port=10050 protocol=tcp accept" >/dev/null 2>&1 \
      && firewall-cmd --reload >/dev/null 2>&1 && ok "firewalld: 10050/tcp allowed from ${ZBX_SERVER}" \
      || warn "could not update firewalld"
  elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow from "${ZBX_SERVER}" to any port 10050 proto tcp >/dev/null 2>&1 && ok "ufw: 10050/tcp allowed from ${ZBX_SERVER}" || warn "could not update ufw"
  else
    echo "No active host firewall detected; skipping 10050 rule."
  fi
}

# ---------- menu / input ----------
if [ -z "$TARGET" ]; then
  if [ -t 0 ]; then
    echo
    echo "What do you want to install?"
    echo "  1) Zabbix agent2 ${ZBX_VERSION}"
    echo "  2) Wazuh agent ${WAZUH_VERSION}"
    echo "  3) Both"
    read -r -p "Choose 1, 2 or 3: " c || true
    case "$c" in 1) TARGET=zabbix ;; 2) TARGET=wazuh ;; 3) TARGET=both ;; *) die "Invalid choice" ;; esac
  else
    die "No -t given and no terminal for the menu"
  fi
fi
case "$TARGET" in zabbix|wazuh|both) ;; *) die "-t must be zabbix, wazuh or both" ;; esac
valid "$AGENT_NAME" || die "Invalid agent name"

WANT_ZBX=0; WANT_WAZ=0
{ [ "$TARGET" = zabbix ] || [ "$TARGET" = both ]; } && WANT_ZBX=1
{ [ "$TARGET" = wazuh ]  || [ "$TARGET" = both ]; } && WANT_WAZ=1

if [ $WANT_ZBX -eq 1 ]; then
  [ -n "$ZBX_SERVER" ] || ask ZBX_SERVER "Zabbix server IP/hostname"
  valid "$ZBX_SERVER" || die "Invalid Zabbix server value"
fi
if [ $WANT_WAZ -eq 1 ]; then
  [ -n "$WAZUH_MANAGER" ] || ask WAZUH_MANAGER "Wazuh manager IP/hostname" "${ZBX_SERVER:-}"
  valid "$WAZUH_MANAGER" || die "Invalid Wazuh manager value"
fi
[ -t 0 ] && [ -z "${NO_NAME_PROMPT:-}" ] && ask AGENT_NAME "Agent name" "$AGENT_NAME"

# Do not put the Wazuh agent on the Wazuh manager itself
if [ $WANT_WAZ -eq 1 ] && { [ -d /var/ossec/etc ] && systemctl list-unit-files 2>/dev/null | grep -q '^wazuh-manager'; }; then
  warn "This host runs wazuh-manager (it already monitors itself). Skipping Wazuh agent."
  WANT_WAZ=0
fi
if [ $WANT_ZBX -eq 1 ] && systemctl list-unit-files 2>/dev/null | grep -q '^zabbix-server'; then
  warn "This host runs zabbix-server. Installing agent2 here may conflict with an existing zabbix-agent on port 10050."
  if systemctl is-active --quiet zabbix-agent 2>/dev/null; then
    warn "zabbix-agent is already running here; skipping Zabbix agent2."
    WANT_ZBX=0
  fi
fi

# ---------- connectivity (warnings only) ----------
say "Checking connectivity"
[ $WANT_ZBX -eq 1 ] && tcp_test "$ZBX_SERVER" 10051 "Zabbix server"
if [ $WANT_WAZ -eq 1 ]; then
  tcp_test "$WAZUH_MANAGER" 1514 "Wazuh manager (events)"
  tcp_test "$WAZUH_MANAGER" 1515 "Wazuh manager (enrollment)"
fi

# ---------- Zabbix agent2 ----------
install_zabbix() {
  say "Installing Zabbix agent2 ${ZBX_VERSION}"
  if [ "$FAMILY" = rpm ]; then
    case "$OSMAJOR" in 8|9) ;; *) die "Zabbix repo for EL${OSMAJOR} not handled by this script" ;; esac
    local url="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/rhel/${OSMAJOR}/x86_64/zabbix-release-${ZBX_VERSION}-1.el${OSMAJOR}.noarch.rpm"
    [ "$ARCH" = x86_64 ] || die "Only x86_64 handled for RPM hosts"
    rpm -q zabbix-release >/dev/null 2>&1 || rpm -Uvh "$url"
    # Some distros ship Zabbix in EPEL, which would win over the official repo
    if [ -f /etc/yum.repos.d/epel.repo ]; then
      grep -q 'excludepkgs=zabbix' /etc/yum.repos.d/epel.repo || sed -i '/^\[epel\]/a excludepkgs=zabbix*' /etc/yum.repos.d/epel.repo
    fi
    "$PM" clean all >/dev/null 2>&1 || true
    "$PM" install -y zabbix-agent2
  else
    command -v wget >/dev/null 2>&1 || { apt-get update -y; apt-get install -y wget ca-certificates; }
    local dist="$OSID" ver="$OSVER" f
    [ "$dist" = debian ] && ver="$OSMAJOR"
    case "$dist" in ubuntu|debian) ;; *) dist=$( [[ " $OSLIKE " == *" ubuntu "* ]] && echo ubuntu || echo debian ) ;; esac
    f="zabbix-release_${ZBX_VERSION}-1+${dist}${ver}_all.deb"
    wget -q -O "/tmp/$f" "https://repo.zabbix.com/zabbix/${ZBX_VERSION}/${dist}/pool/main/z/zabbix-release/${f}" \
      || die "Cannot download $f (OS version not published for Zabbix ${ZBX_VERSION}?)"
    dpkg -i "/tmp/$f"; rm -f "/tmp/$f"
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y zabbix-agent2
  fi

  local conf=/etc/zabbix/zabbix_agent2.conf
  [ -f "$conf" ] || die "$conf not found after install"
  cp -n "$conf" "${conf}.orig"
  # HostMetadata=Linux lets the Zabbix server add this host by itself (see setup-autoreg.sh)
  sed -i -E "s|^Server=.*|Server=${ZBX_SERVER}|; s|^ServerActive=.*|ServerActive=${ZBX_SERVER}|; s|^Hostname=.*|Hostname=${AGENT_NAME}|; s|^HostMetadata=.*|HostMetadata=Linux|" "$conf"
  # Make sure the three keys exist exactly once, uncommented
  for k in Server ServerActive Hostname HostMetadata; do
    case "$k" in Hostname) v="$AGENT_NAME" ;; HostMetadata) v="Linux" ;; *) v="$ZBX_SERVER" ;; esac
    grep -q "^${k}=" "$conf" || echo "${k}=${v}" >> "$conf"
  done
  # SELinux: allow the agent to be reached on 10050 (standard context already covers it on EL)
  fw_open_zabbix
  systemctl enable --now zabbix-agent2
  systemctl restart zabbix-agent2
  sleep 2
  if systemctl is-active --quiet zabbix-agent2; then ok "zabbix-agent2 is running"; else warn "zabbix-agent2 not running: journalctl -u zabbix-agent2 -n 30"; fi
  grep -E '^(Server|ServerActive|Hostname|HostMetadata)=' "$conf"
}

# ---------- Wazuh agent ----------
install_wazuh() {
  say "Installing Wazuh agent ${WAZUH_VERSION}.x"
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
    WAZUH_MANAGER="$WAZUH_MANAGER" WAZUH_AGENT_NAME="$AGENT_NAME" "$PM" install -y "wazuh-agent-${WAZUH_VERSION}.*"
  else
    apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl gnupg apt-transport-https ca-certificates
    curl -fsSL https://packages.wazuh.com/key/GPG-KEY-WAZUH | gpg --no-default-keyring --keyring gnupg-ring:/usr/share/keyrings/wazuh.gpg --import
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
  if systemctl is-active --quiet wazuh-agent; then ok "wazuh-agent is running"; else warn "wazuh-agent not running: tail /var/ossec/logs/ossec.log"; fi
  grep -m1 '<address>' "$conf" || true
  # Hold the package so a routine 'update' cannot make the agent newer than the manager
  if [ "$FAMILY" = deb ]; then apt-mark hold wazuh-agent >/dev/null 2>&1 || true
  else grep -q 'exclude=wazuh-agent' /etc/yum.conf 2>/dev/null || { [ "$PM" = dnf ] && echo 'excludepkgs=wazuh-agent' >> /etc/dnf/dnf.conf || true; }
  fi
}

[ $WANT_ZBX -eq 1 ] && install_zabbix
[ $WANT_WAZ -eq 1 ] && install_wazuh

say "Done"
cat <<EOF

Next steps
  Zabbix : the host '${AGENT_NAME}' appears by itself in Monitoring > Hosts
           within 1-2 minutes (needs setup-autoreg.sh run once on the server).
           Without it: Data collection > Hosts > Create host, Host name = ${AGENT_NAME},
           template "Linux by Zabbix agent active"
  Wazuh  : Dashboard > Agents > '${AGENT_NAME}' should be Active within ~1 minute

Log: ${LOG}
EOF
