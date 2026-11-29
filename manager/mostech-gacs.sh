#!/usr/bin/env bash
# ==============================================================================
# MOSTECH GACS MANAGER v1.2
# Multi-instance GenieACS orchestration tool with auto port allocation,
# isolated databases, Nginx reverse proxy, wildcard SSL via Cloudflare,
# and L2TP VPN integration for ONU-to-ACS connectivity.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAIN_DIR="$(dirname "$SCRIPT_DIR")"
INSTANCES_DIR="${MAIN_DIR}/instances"
SOURCE_DIR="${MAIN_DIR}/source"
MANAGER_DIR="${MAIN_DIR}/manager"
LOG_FILE="${MANAGER_DIR}/log.txt"
CONFIG_FILE="${MANAGER_DIR}/config.conf"
NGINX_DIR="${MANAGER_DIR}/nginx"
NGINX_CONF_DIR="${NGINX_DIR}/conf.d"
SSL_DIR="${NGINX_DIR}/ssl"
VERSION_TAG="v1.2"
PARAM_DIR="${SOURCE_DIR}/GACS-Ubuntu-22.04/parameter"
ROUTES_FILE="/etc/l2tp-onu-routes.conf"

# SkyGenPanel (operator panel + customer portal, 1 per instance)
PANEL_SRC_DIR="${SOURCE_DIR}/panel"
PANEL_IMAGE="gacs-farm/skygenpanel:latest"
DEFAULT_PANEL_REPO="https://github.com/nasrulmufid/gacs-panel-by-skydashnet.git"
DEFAULT_PANEL_BRANCH="main"

# L2TP Configuration
L2TP_CONFIG="/etc/xl2tpd/xl2tpd.conf"
PPP_CONFIG="/etc/ppp/options.xl2tpd"
CHAP_SECRETS="/etc/ppp/chap-secrets"
L2TP_SUBNET="172.16.101.0/24"
L2TP_LOCAL_IP="172.16.101.1"
L2TP_IP_START=10
L2TP_IP_END=100
L2TP_IP_BASE="172.16.101"

mkdir -p "$INSTANCES_DIR" "$NGINX_CONF_DIR" "$SSL_DIR"

# --- Root Check ---
if [ "$(id -u)" -ne 0 ]; then
  echo -e "\033[0;31m✘ Script ini harus dijalankan sebagai root!\033[0m"
  echo "  Gunakan: sudo $0"
  exit 1
fi

# --- Dependency Check ---
check_dependencies() {
  local missing=()
  command -v docker &>/dev/null || missing+=("docker")
  command -v curl &>/dev/null || missing+=("curl")
  command -v git &>/dev/null || missing+=("git")

  # Docker Compose v2 (plugin) or v1 (standalone)
  if docker compose version &>/dev/null 2>&1; then
    DOCKER_COMPOSE="docker compose"
  elif command -v docker-compose &>/dev/null; then
    DOCKER_COMPOSE="docker-compose"
  else
    missing+=("docker-compose")
  fi

  if [ ${#missing[@]} -gt 0 ]; then
    echo -e "\033[0;31m✘ Dependencies belum terinstall: ${missing[*]}\033[0m"
    echo "  Install dulu sebelum menjalankan manager."
    echo "  Docker: https://docs.docker.com/engine/install/ubuntu/"
    exit 1
  fi
}
check_dependencies

# --- Firewall Abstraction (iptables vs nftables) ---
detect_firewall() {
  if command -v iptables &>/dev/null; then
    FW_CMD="iptables"
    FW_SAVE="iptables-save"
  elif command -v iptables-legacy &>/dev/null; then
    FW_CMD="iptables-legacy"
    FW_SAVE="iptables-legacy-save"
  else
    FW_CMD=""
    FW_SAVE=""
  fi
}
detect_firewall

fw_add() { [ -n "$FW_CMD" ] && $FW_CMD "$@" 2>/dev/null; }
fw_del() { [ -n "$FW_CMD" ] && $FW_CMD "$@" 2>/dev/null; }
fw_save() {
  [ -z "$FW_CMD" ] && return 0
  mkdir -p /etc/iptables 2>/dev/null
  $FW_SAVE > /etc/iptables/rules.v4 2>/dev/null
}

# --- Colors ---
R='\033[0;31m'
G='\033[0;32m'
Y='\033[0;33m'
B='\033[0;34m'
C='\033[0;36m'
W='\033[1;37m'
D='\033[0;90m'
N='\033[0m'

# --- Helpers ---
info()    { echo -e "${C}ℹ ${N}$1"; }
ok()      { echo -e "${G}✔ ${N}$1"; }
warn()    { echo -e "${Y}⚠ ${N}$1"; }
err()     { echo -e "${R}✘ ${N}$1"; }
step()    { echo -e "${B}► ${N}$1"; }
header()  { echo -e "\n${W}═══ $1 ═══${N}"; }
divider() { echo -e "${D}──────────────────────────────────────────${N}"; }

log_action() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$1] $2" >> "$LOG_FILE"
}

# --- Config ---
load_config() {
  BASE_DOMAIN="" CF_API_TOKEN="" CF_EMAIL="" SSL_ENABLED="" PANEL_REPO="" PANEL_BRANCH=""
  [ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE"
  PANEL_REPO="${PANEL_REPO//$'\r'/}"
  PANEL_BRANCH="${PANEL_BRANCH//$'\r'/}"
  if [[ ! "$PANEL_REPO" =~ ^(https?://|git@|ssh://) ]]; then
    PANEL_REPO="$DEFAULT_PANEL_REPO"
  fi
  PANEL_BRANCH="${PANEL_BRANCH:-$DEFAULT_PANEL_BRANCH}"
}

save_config() {
  cat > "$CONFIG_FILE" <<EOF
BASE_DOMAIN="$BASE_DOMAIN"
CF_API_TOKEN="$CF_API_TOKEN"
CF_EMAIL="$CF_EMAIL"
SSL_ENABLED="$SSL_ENABLED"
PANEL_REPO="$PANEL_REPO"
PANEL_BRANCH="$PANEL_BRANCH"
EOF
}

# --- Port Allocator ---
get_random_free_port() {
  local port
  while true; do
    port=$(shuf -i 1000-9999 -n 1)
    if ! ss -tuln | grep -q ":${port} "; then
      echo "$port"
      return
    fi
  done
}

# --- Counters ---
count_instances() {
  shopt -s nullglob
  local DIRS=("$INSTANCES_DIR"/*/)
  shopt -u nullglob
  echo "${#DIRS[@]}"
}

generate_random_password() {
  local length=${1:-12}
  local chars="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
  local password=""
  for ((i=0; i<length; i++)); do
    password+=${chars:$((RANDOM % ${#chars})):1}
  done
  echo "$password"
}

# ╔══════════════════════════════════════╗
# ║      ONU ROUTE MANAGEMENT            ║
# ╚══════════════════════════════════════╝

add_onu_route() {
  local subnet="$1"
  local via_ip="$2"
  local instance="$3"

  # Try to add route immediately (may fail if MikroTik not connected yet — this is normal)
  if ip route show | grep -q "$subnet"; then
    warn "Route $subnet already exists, updating persistent config."
  else
    ip route add "$subnet" via "$via_ip" 2>/dev/null
    if [ $? -eq 0 ]; then
      ok "Route added: ${W}$subnet${N} via ${W}$via_ip${N}"
    else
      # Gateway unreachable = MikroTik belum connect, route akan otomatis aktif via PPP hooks
      ok "Route ${W}$subnet${N} via ${W}$via_ip${N} saved."
      info "Route akan otomatis aktif saat MikroTik connect via L2TP."
    fi
  fi

  # Remove existing entry for this instance to avoid duplicates
  [ -f "$ROUTES_FILE" ] && sed -i "/^$instance /d" "$ROUTES_FILE"

  # Save to persistent file
  echo "$instance $subnet $via_ip" >> "$ROUTES_FILE"
  # Save to instance dir
  echo "$subnet" > "$INSTANCES_DIR/$instance/.onu_subnet"

  # Ensure PPP hooks are installed for auto route on connect/disconnect
  install_ppp_route_hooks

  log_action "ROUTE" "Added: $subnet via $via_ip (instance: $instance)"
}

remove_onu_route() {
  local instance="$1"
  local subnet_file="$INSTANCES_DIR/$instance/.onu_subnet"

  if [ -f "$subnet_file" ]; then
    local subnet
    subnet=$(cat "$subnet_file")
    ip route del "$subnet" 2>/dev/null
    ok "Route removed: ${W}$subnet${N}"

    # Remove from persistent file
    [ -f "$ROUTES_FILE" ] && sed -i "/^$instance /d" "$ROUTES_FILE"
    rm -f "$subnet_file"
    log_action "ROUTE" "Removed: $subnet (instance: $instance)"
  fi
}

restore_onu_routes() {
  # Called on system boot to re-add all ONU routes
  if [ ! -f "$ROUTES_FILE" ]; then return; fi
  while IFS=' ' read -r inst subnet via_ip; do
    [[ -z "$inst" || "$inst" =~ ^# ]] && continue
    if ! ip route show | grep -q "$subnet"; then
      ip route add "$subnet" via "$via_ip" 2>/dev/null
    fi
  done < "$ROUTES_FILE"
}

install_ppp_route_hooks() {
  # Install PPP ip-up/ip-down hooks for automatic ONU route management
  # When MikroTik connects via L2TP → routes auto-added
  # When MikroTik disconnects → routes auto-removed
  local hook_up="/etc/ppp/ip-up.d/onu-routes"
  local hook_down="/etc/ppp/ip-down.d/onu-routes"

  mkdir -p /etc/ppp/ip-up.d /etc/ppp/ip-down.d

  cat > "$hook_up" <<'HOOKEOF'
#!/bin/bash
# GACS-Farm: Auto-add ONU routes when L2TP/PPP session comes up
# Called by pppd with args: interface tty speed local_ip remote_ip
REMOTE_IP="$5"
ROUTES_FILE="/etc/l2tp-onu-routes.conf"
[ ! -f "$ROUTES_FILE" ] && exit 0
while IFS=' ' read -r instance subnet via_ip; do
    [[ -z "$instance" || "$instance" =~ ^# ]] && continue
    if [ "$via_ip" == "$REMOTE_IP" ]; then
        ip route replace "$subnet" via "$via_ip" 2>/dev/null
        logger -t gacs-route "PPP up: added route $subnet via $via_ip (instance: $instance)"
    fi
done < "$ROUTES_FILE"
exit 0
HOOKEOF
  chmod +x "$hook_up"

  cat > "$hook_down" <<'HOOKEOF'
#!/bin/bash
# GACS-Farm: Auto-remove ONU routes when L2TP/PPP session goes down
# Called by pppd with args: interface tty speed local_ip remote_ip
REMOTE_IP="$5"
ROUTES_FILE="/etc/l2tp-onu-routes.conf"
[ ! -f "$ROUTES_FILE" ] && exit 0
while IFS=' ' read -r instance subnet via_ip; do
    [[ -z "$instance" || "$instance" =~ ^# ]] && continue
    if [ "$via_ip" == "$REMOTE_IP" ]; then
        ip route del "$subnet" via "$via_ip" 2>/dev/null
        logger -t gacs-route "PPP down: removed route $subnet via $via_ip (instance: $instance)"
    fi
done < "$ROUTES_FILE"
exit 0
HOOKEOF
  chmod +x "$hook_down"
}

setup_route_persistence() {
  # Install PPP hooks for automatic route management on connect/disconnect
  install_ppp_route_hooks

  # Add @reboot cron as fallback to restore routes after reboot
  local cron_cmd="@reboot sleep 30 && [ -f $ROUTES_FILE ] && while IFS=' ' read -r i s v; do ip route add \$s via \$v 2>/dev/null; done < $ROUTES_FILE"
  if ! crontab -l 2>/dev/null | grep -q "l2tp-onu-routes"; then
    (crontab -l 2>/dev/null; echo "$cron_cmd # l2tp-onu-routes") | crontab -
  fi
  ok "Route persistence enabled (PPP hooks + cron @reboot)."
}

# ╔══════════════════════════════════════╗
# ║         L2TP FUNCTIONS               ║
# ╚══════════════════════════════════════╝

check_l2tp_installed() {
  if dpkg -l xl2tpd 2>/dev/null | grep -q "^ii" && \
     [ -f "$L2TP_CONFIG" ] && \
     systemctl is-enabled xl2tpd >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

get_public_ip() {
  curl -s -4 --max-time 5 ifconfig.me 2>/dev/null || \
  curl -s -4 --max-time 5 icanhazip.com 2>/dev/null || \
  echo "N/A"
}

get_default_interface() {
  ip route | grep default | awk '{print $5}' | head -n1
}

get_next_l2tp_ip() {
  local assigned_ips=()
  if [ -f "$CHAP_SECRETS" ]; then
    while IFS= read -r line; do
      [[ $line =~ ^#.*$ ]] || [[ -z $line ]] && continue
      local ip=$(echo "$line" | awk '{print $4}')
      [[ -n "$ip" ]] && assigned_ips+=("$ip")
    done < "$CHAP_SECRETS"
  fi

  for i in $(seq $L2TP_IP_START $L2TP_IP_END); do
    local test_ip="${L2TP_IP_BASE}.${i}"
    local found=0
    for aip in "${assigned_ips[@]}"; do
      [[ "$aip" == "$test_ip" ]] && { found=1; break; }
    done
    if [ $found -eq 0 ]; then
      echo "$test_ip"
      return 0
    fi
  done
  return 1
}

l2tp_user_exists() {
  grep -q "^$1\s" "$CHAP_SECRETS" 2>/dev/null
}

create_l2tp_user() {
  local username="$1"
  local password="$2"
  local ip_addr="$3"

  if ! check_l2tp_installed; then
    return 1
  fi

  if l2tp_user_exists "$username"; then
    warn "L2TP user '$username' sudah ada, skip."
    return 0
  fi

  printf "%-20s *       %-20s %s\n" "$username" "$password" "$ip_addr" >> "$CHAP_SECRETS"
  systemctl restart xl2tpd >/dev/null 2>&1
  log_action "L2TP" "User '$username' created (IP: $ip_addr)"
  return 0
}

delete_l2tp_user() {
  local username="$1"

  if ! [ -f "$CHAP_SECRETS" ]; then return 1; fi
  if ! l2tp_user_exists "$username"; then return 0; fi

  sed -i "/^$username\s/d" "$CHAP_SECRETS"
  systemctl restart xl2tpd >/dev/null 2>&1
  log_action "L2TP" "User '$username' deleted"
  return 0
}

install_l2tp_server() {
  header "INSTALL L2TP SERVER"

  if check_l2tp_installed; then
    ok "L2TP server sudah terinstall."
    return 0
  fi

  local PUBLIC_IP=$(get_public_ip)
  local DEFAULT_INTERFACE=$(get_default_interface)

  if [ -z "$DEFAULT_INTERFACE" ]; then
    err "Cannot detect default network interface!"
    return 1
  fi

  info "Public IP: ${W}$PUBLIC_IP${N}"
  info "Interface: ${W}$DEFAULT_INTERFACE${N}"

  # Step 1: Install packages
  step "[1/5] Installing packages..."
  DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1
  # Core packages
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq xl2tpd ppp socat curl >/dev/null 2>&1
  # Firewall persistence (may fail on some distros, non-fatal)
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iptables-persistent >/dev/null 2>&1 || \
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq netfilter-persistent >/dev/null 2>&1 || \
    warn "iptables-persistent not available, firewall rules may not persist after reboot."
  # Ensure iptables command is available (for nftables-based distros)
  if ! command -v iptables &>/dev/null && ! command -v iptables-legacy &>/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iptables >/dev/null 2>&1
  fi
  detect_firewall
  if [ $? -ne 0 ] || ! dpkg -l xl2tpd 2>/dev/null | grep -q "^ii"; then
    err "Package installation failed!"; return 1
  fi
  ok "Packages installed."

  # Step 2: Configure xl2tpd
  step "[2/5] Configuring L2TP server..."
  [ -f "$L2TP_CONFIG" ] && cp "$L2TP_CONFIG" "${L2TP_CONFIG}.backup"
  cat > "$L2TP_CONFIG" <<EOF
[global]
port = 1701
access control = no

[lns default]
ip range = ${L2TP_IP_BASE}.${L2TP_IP_START}-${L2TP_IP_BASE}.${L2TP_IP_END}
local ip = ${L2TP_LOCAL_IP}
require chap = yes
refuse pap = yes
require authentication = yes
name = L2TPServer
ppp debug = yes
pppoptfile = $PPP_CONFIG
length bit = yes
EOF

  cat > "$PPP_CONFIG" <<EOF
ipcp-accept-local
ipcp-accept-remote
ms-dns 8.8.8.8
ms-dns 8.8.4.4
noccp
auth
mtu 1410
mru 1410
nodefaultroute
debug
proxyarp
require-chap
refuse-pap
EOF

  if [ ! -f "$CHAP_SECRETS" ]; then
    cat > "$CHAP_SECRETS" <<EOF
# Secrets for authentication using CHAP
# client        server  secret                  IP addresses
EOF
  fi
  ok "L2TP configured."

  # Step 3: Firewall
  step "[3/5] Configuring firewall..."
  grep -q "net.ipv4.ip_forward=1" /etc/sysctl.conf 2>/dev/null || echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1
  sysctl -p >/dev/null 2>&1
  fw_add -t nat -A POSTROUTING -s $L2TP_SUBNET -o "$DEFAULT_INTERFACE" -j MASQUERADE
  fw_add -A FORWARD -s $L2TP_SUBNET -j ACCEPT
  fw_add -A FORWARD -d $L2TP_SUBNET -j ACCEPT
  fw_add -A INPUT -p udp --dport 1701 -j ACCEPT
  fw_save
  ok "Firewall configured."

  # Step 4: Start services
  step "[4/5] Starting L2TP service..."
  systemctl enable xl2tpd >/dev/null 2>&1
  systemctl start xl2tpd >/dev/null 2>&1
  sleep 2
  if systemctl is-active --quiet xl2tpd; then
    ok "xl2tpd running."
  else
    warn "xl2tpd may need manual check."
  fi

  # Step 5: Enable persistence
  step "[5/5] Enabling persistence..."
  systemctl enable netfilter-persistent >/dev/null 2>&1 || \
    systemctl enable iptables >/dev/null 2>&1 || true
  # Install PPP hooks for automatic ONU route management
  install_ppp_route_hooks
  ok "Done."

  log_action "L2TP" "L2TP server installed (IP: $PUBLIC_IP, IF: $DEFAULT_INTERFACE)"
  echo ""
  ok "L2TP Server installed! Listening on ${W}$PUBLIC_IP:1701${N}"
  info "VPN Subnet: ${W}$L2TP_SUBNET${N} | Local IP: ${W}$L2TP_LOCAL_IP${N}"
}

uninstall_l2tp_server() {
  header "UNINSTALL L2TP SERVER"

  if ! check_l2tp_installed; then
    info "L2TP server belum terinstall."
    return 0
  fi

  warn "Ini akan menghapus L2TP server dan semua user VPN!"
  read -p "$(echo -e "${R}✘${N} Ketik ${W}UNINSTALL${N} untuk konfirmasi: ")" CONFIRM
  if [ "$CONFIRM" != "UNINSTALL" ]; then
    warn "Cancelled."; return 0
  fi

  local DEFAULT_INTERFACE=$(get_default_interface)

  step "Stopping services..."
  systemctl stop xl2tpd 2>/dev/null
  systemctl disable xl2tpd 2>/dev/null

  step "Removing firewall rules..."
  fw_del -D INPUT -p udp --dport 1701 -j ACCEPT
  fw_del -D FORWARD -s $L2TP_SUBNET -j ACCEPT
  fw_del -D FORWARD -d $L2TP_SUBNET -j ACCEPT
  fw_del -t nat -D POSTROUTING -s $L2TP_SUBNET -o "$DEFAULT_INTERFACE" -j MASQUERADE
  fw_save

  step "Cleaning config files..."
  rm -f "$PPP_CONFIG"
  [ -f "$L2TP_CONFIG" ] && echo "" > "$L2TP_CONFIG"
  [ -f "$CHAP_SECRETS" ] && {
    echo "# Secrets for authentication using CHAP" > "$CHAP_SECRETS"
    echo "# client        server  secret                  IP addresses" >> "$CHAP_SECRETS"
  }

  read -p "$(echo -e "${Y}?${N} Hapus packages juga? (xl2tpd, ppp, socat) (y/n): ")" RM_PKG
  if [[ "$RM_PKG" == "y" || "$RM_PKG" == "Y" ]]; then
    step "Removing packages..."
    apt-get remove --purge -y xl2tpd ppp socat >/dev/null 2>&1
    apt-get autoremove -y >/dev/null 2>&1
    ok "Packages removed."
  fi

  pkill -9 pppd 2>/dev/null
  for iface in $(ip link show 2>/dev/null | grep "ppp" | cut -d: -f2 | tr -d ' '); do
    ip link delete "$iface" 2>/dev/null
  done

  log_action "L2TP" "L2TP server uninstalled"
  ok "L2TP server removed."
}

# ╔══════════════════════════════════════╗
# ║    SERVICES INSTALL / UNINSTALL      ║
# ╚══════════════════════════════════════╝

install_certbot() {
  header "INSTALL CERTBOT"
  step "Pulling certbot/dns-cloudflare image..."
  docker pull certbot/dns-cloudflare
  if [ $? -eq 0 ]; then
    ok "Certbot ready."
    log_action "SERVICE" "Certbot image pulled"
  else
    err "Failed to pull certbot image."
  fi
}

uninstall_certbot() {
  header "UNINSTALL CERTBOT"
  warn "Ini akan menghapus certbot image dan sertifikat SSL!"
  read -p "$(echo -e "${Y}?${N} Lanjutkan? (y/n): ")" CONFIRM
  [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]] && { warn "Cancelled."; return; }

  step "Removing certbot image..."
  docker rmi certbot/dns-cloudflare 2>/dev/null
  ok "Certbot image removed."

  if [ -d "$SSL_DIR/live" ]; then
    step "Removing SSL certificates..."
    rm -rf "$SSL_DIR/live" "$SSL_DIR/archive" "$SSL_DIR/renewal" "$SSL_DIR/accounts"
    SSL_ENABLED=""
    load_config
    SSL_ENABLED=""
    save_config
    ok "SSL certificates removed."
  fi

  # Remove cron job
  crontab -l 2>/dev/null | grep -v "certbot/dns-cloudflare renew" | crontab - 2>/dev/null

  log_action "SERVICE" "Certbot uninstalled"
  ok "Certbot removed."
}

install_nginx_service() {
  header "INSTALL NGINX PROXY"
  setup_nginx
  log_action "SERVICE" "Nginx proxy installed"
}

uninstall_nginx_service() {
  header "UNINSTALL NGINX PROXY"

  local nginx_running
  nginx_running=$(docker ps -q -f name=mostech-nginx-proxy)

  if [ -z "$nginx_running" ] && [ ! -f "$NGINX_DIR/docker-compose.yml" ]; then
    info "Nginx proxy belum terinstall."
    return 0
  fi

  warn "Ini akan menghapus Nginx proxy dan semua konfigurasi subdomain!"
  read -p "$(echo -e "${Y}?${N} Lanjutkan? (y/n): ")" CONFIRM
  [[ "$CONFIRM" != "y" && "$CONFIRM" != "Y" ]] && { warn "Cancelled."; return; }

  step "Stopping Nginx container..."
  (cd "$NGINX_DIR" && $DOCKER_COMPOSE down 2>/dev/null)

  step "Removing config files..."
  rm -f "$NGINX_DIR/docker-compose.yml"
  rm -f "$NGINX_DIR/nginx.conf"
  rm -rf "$NGINX_CONF_DIR"
  mkdir -p "$NGINX_CONF_DIR"

  log_action "SERVICE" "Nginx proxy uninstalled"
  ok "Nginx proxy removed."
}

services_install_menu() {
  header "INSTALL SERVICES"

  local l2tp_status nginx_status certbot_status

  check_l2tp_installed && l2tp_status="${G}Installed${N}" || l2tp_status="${D}Not installed${N}"

  docker ps -q -f name=mostech-nginx-proxy >/dev/null 2>&1 && \
    [ -n "$(docker ps -q -f name=mostech-nginx-proxy)" ] && \
    nginx_status="${G}Running${N}" || nginx_status="${D}Not running${N}"

  docker image inspect certbot/dns-cloudflare >/dev/null 2>&1 && \
    certbot_status="${G}Ready${N}" || certbot_status="${D}Not installed${N}"

  echo ""
  echo -e "  ${W}1.${N} L2TP Server      [$l2tp_status]"
  echo -e "  ${W}2.${N} Nginx Proxy      [$nginx_status]"
  echo -e "  ${W}3.${N} Certbot (SSL)    [$certbot_status]"
  echo -e "  ${W}4.${N} Install All"
  echo -e "  ${W}0.${N} Back"
  divider
  read -p "$(echo -e "${B}►${N} Pilihan: ")" SVC_CHOICE

  case $SVC_CHOICE in
    1) install_l2tp_server ;;
    2) install_nginx_service ;;
    3) install_certbot ;;
    4)
      install_l2tp_server
      install_nginx_service
      install_certbot
      echo ""
      ok "All services installed."
      ;;
    0) return ;;
    *) err "Invalid." ;;
  esac
}

services_uninstall_menu() {
  header "UNINSTALL SERVICES"

  local l2tp_status nginx_status certbot_status

  check_l2tp_installed && l2tp_status="${G}Installed${N}" || l2tp_status="${D}Not installed${N}"

  [ -n "$(docker ps -q -f name=mostech-nginx-proxy 2>/dev/null)" ] && \
    nginx_status="${G}Running${N}" || nginx_status="${D}Not running${N}"

  docker image inspect certbot/dns-cloudflare >/dev/null 2>&1 && \
    certbot_status="${G}Installed${N}" || certbot_status="${D}Not installed${N}"

  echo ""
  echo -e "  ${W}1.${N} L2TP Server      [$l2tp_status]"
  echo -e "  ${W}2.${N} Nginx Proxy      [$nginx_status]"
  echo -e "  ${W}3.${N} Certbot (SSL)    [$certbot_status]"
  echo -e "  ${W}4.${N} Uninstall All"
  echo -e "  ${W}0.${N} Back"
  divider
  read -p "$(echo -e "${B}►${N} Pilihan: ")" SVC_CHOICE

  case $SVC_CHOICE in
    1) uninstall_l2tp_server ;;
    2) uninstall_nginx_service ;;
    3) uninstall_certbot ;;
    4)
      uninstall_l2tp_server
      uninstall_nginx_service
      uninstall_certbot
      echo ""
      ok "All services removed."
      ;;
    0) return ;;
    *) err "Invalid." ;;
  esac
}

# ╔══════════════════════════════════════╗
# ║     DOMAIN, CLOUDFLARE & SSL         ║
# ╚══════════════════════════════════════╝

setup_domain() {
  header "SETUP DOMAIN & SSL"
  load_config

  echo -e "\n${W}[ 1/3 ] Domain${N}"
  if [ -n "$BASE_DOMAIN" ]; then
    info "Domain aktif: ${W}$BASE_DOMAIN${N}"
    read -p "$(echo -e "${Y}?${N} Ganti domain? (y/n): ")" CHANGE_DOMAIN
  else
    CHANGE_DOMAIN="y"
  fi

  if [[ "$CHANGE_DOMAIN" == "y" || "$CHANGE_DOMAIN" == "Y" ]]; then
    read -p "$(echo -e "${B}►${N} Masukkan domain (contoh: domain.id): ")" NEW_DOMAIN
    if [[ ! "$NEW_DOMAIN" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
      err "Format domain tidak valid!"; return
    fi
    BASE_DOMAIN="$NEW_DOMAIN"
    ok "Domain: $BASE_DOMAIN"
    echo ""
    warn "Pastikan wildcard DNS aktif: ${W}*.${BASE_DOMAIN} → A → <IP SERVER>${N}"
  fi

  echo -e "\n${W}[ 2/3 ] Cloudflare API Token${N}"
  if [ -n "$CF_API_TOKEN" ]; then
    local masked="${CF_API_TOKEN:0:6}...${CF_API_TOKEN: -4}"
    info "Token: ${D}$masked${N}"
    read -p "$(echo -e "${Y}?${N} Ganti token? (y/n): ")" CHANGE_TOKEN
  else
    CHANGE_TOKEN="y"
  fi

  if [[ "$CHANGE_TOKEN" == "y" || "$CHANGE_TOKEN" == "Y" ]]; then
    read -p "$(echo -e "${B}►${N} Cloudflare API Token: ")" NEW_TOKEN
    [ -z "$NEW_TOKEN" ] && { err "Token kosong!"; return; }

    step "Validating token..."
    local verify_result
    verify_result=$(curl -s -X GET "https://api.cloudflare.com/client/v4/user/tokens/verify" \
      -H "Authorization: Bearer $NEW_TOKEN" -H "Content-Type: application/json")
    local token_status
    token_status=$(echo "$verify_result" | grep -o '"status":"[^"]*"' | head -1 | cut -d'"' -f4)
    if [ "$token_status" != "active" ]; then
      err "Token tidak valid!"; return
    fi
    ok "Token valid."

    step "Checking zone access for '$BASE_DOMAIN'..."
    local zone_result
    zone_result=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones?name=$BASE_DOMAIN" \
      -H "Authorization: Bearer $NEW_TOKEN" -H "Content-Type: application/json")
    local zone_count
    zone_count=$(echo "$zone_result" | grep -o '"count":[0-9]*' | head -1 | cut -d':' -f2)
    if [ "$zone_count" == "0" ] || [ -z "$zone_count" ]; then
      err "Token tidak punya akses ke zone '$BASE_DOMAIN'!"; return
    fi
    ok "Zone access confirmed."
    CF_API_TOKEN="$NEW_TOKEN"
  fi

  echo -e "\n${W}[ 3/3 ] SSL Certificate${N}"
  if [ -z "$CF_EMAIL" ]; then
    read -p "$(echo -e "${B}►${N} Email untuk Let's Encrypt: ")" CF_EMAIL
  else
    info "Email: $CF_EMAIL"
    read -p "$(echo -e "${Y}?${N} Ganti email? (y/n): ")" CHANGE_EMAIL
    [[ "$CHANGE_EMAIL" == "y" || "$CHANGE_EMAIL" == "Y" ]] && \
      read -p "$(echo -e "${B}►${N} Email baru: ")" CF_EMAIL
  fi

  save_config
  log_action "SETUP" "Domain=$BASE_DOMAIN | CF Token configured | Email=$CF_EMAIL"
  setup_nginx

  echo ""
  read -p "$(echo -e "${Y}?${N} Issue Wildcard SSL Certificate sekarang? (y/n): ")" DO_SSL
  [[ "$DO_SSL" == "y" || "$DO_SSL" == "Y" ]] && issue_ssl_cert
}

issue_ssl_cert() {
  load_config
  if [ -z "$BASE_DOMAIN" ] || [ -z "$CF_API_TOKEN" ] || [ -z "$CF_EMAIL" ]; then
    err "Domain/Token/Email belum dikonfigurasi."; return
  fi

  header "ISSUING WILDCARD SSL"
  info "Domain: ${W}*.${BASE_DOMAIN}${N}"

  cat > "$SSL_DIR/cloudflare.ini" <<EOF
dns_cloudflare_api_token = $CF_API_TOKEN
EOF
  chmod 600 "$SSL_DIR/cloudflare.ini"

  step "Running certbot DNS-01 challenge..."
  docker run --rm \
    -v "$SSL_DIR:/etc/letsencrypt" \
    -v "$SSL_DIR/cloudflare.ini:/cloudflare.ini:ro" \
    certbot/dns-cloudflare certonly \
    --dns-cloudflare \
    --dns-cloudflare-credentials /cloudflare.ini \
    --dns-cloudflare-propagation-seconds 30 \
    -d "*.${BASE_DOMAIN}" -d "${BASE_DOMAIN}" \
    --agree-tos --no-eff-email --email "$CF_EMAIL" -n

  if [ -f "$SSL_DIR/live/${BASE_DOMAIN}/fullchain.pem" ]; then
    ok "Wildcard SSL certificate issued!"
    SSL_ENABLED="true"
    save_config
    log_action "SSL" "Wildcard cert for *.${BASE_DOMAIN} issued"
    update_nginx_ssl
    reload_nginx
    setup_ssl_renewal
    ok "SSL/HTTPS aktif."
  else
    err "Certificate issuance failed."
    log_action "SSL" "FAILED - cert for *.${BASE_DOMAIN}"
  fi
}

update_nginx_ssl() {
  load_config
  cat > "$NGINX_DIR/nginx.conf" <<'NGINXCONF'
worker_processes auto;
events { worker_connections 1024; }
http {
    sendfile on;
    keepalive_timeout 65;
    client_max_body_size 100M;
    access_log /var/log/nginx/access.log;
    error_log /var/log/nginx/error.log;
    server {
        listen 80 default_server;
        server_name _;
        return 444;
    }
    server {
        listen 443 ssl default_server;
        server_name _;
        ssl_certificate /etc/letsencrypt/live/SSL_DOMAIN/fullchain.pem;
        ssl_certificate_key /etc/letsencrypt/live/SSL_DOMAIN/privkey.pem;
        return 444;
    }
    include /etc/nginx/conf.d/*.conf;
}
NGINXCONF
  sed -i "s|SSL_DOMAIN|${BASE_DOMAIN}|g" "$NGINX_DIR/nginx.conf"

  cat > "$NGINX_DIR/docker-compose.yml" <<'DCOMPOSE'
services:
  nginx-proxy:
    image: nginx:alpine
    container_name: mostech-nginx-proxy
    restart: always
    ports:
      - "80:80"
      - "443:443"
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - ./nginx.conf:/etc/nginx/nginx.conf:ro
      - ./conf.d:/etc/nginx/conf.d:ro
      - ./ssl:/etc/letsencrypt:ro
DCOMPOSE

  ok "Nginx reconfigured with SSL."
  (cd "$NGINX_DIR" && $DOCKER_COMPOSE down && $DOCKER_COMPOSE up -d)
  log_action "NGINX" "Restarted with SSL"
  regenerate_all_nginx_confs
}

setup_ssl_renewal() {
  local cron_cmd="0 3 * * * docker run --rm -v $SSL_DIR:/etc/letsencrypt -v $SSL_DIR/cloudflare.ini:/cloudflare.ini:ro certbot/dns-cloudflare renew --dns-cloudflare --dns-cloudflare-credentials /cloudflare.ini --quiet && docker exec mostech-nginx-proxy nginx -s reload"
  if ! crontab -l 2>/dev/null | grep -q "certbot/dns-cloudflare renew"; then
    (crontab -l 2>/dev/null; echo "$cron_cmd") | crontab -
    ok "Auto-renewal scheduled (daily 03:00)."
  else
    ok "Auto-renewal already scheduled."
  fi
}

# ╔══════════════════════════════════════╗
# ║          NGINX MANAGEMENT            ║
# ╚══════════════════════════════════════╝

setup_nginx() {
  step "Checking Nginx reverse proxy..."
  load_config

  if [ ! -f "$NGINX_DIR/nginx.conf" ]; then
    cat > "$NGINX_DIR/nginx.conf" <<'NGINXCONF'
worker_processes auto;
events { worker_connections 1024; }
http {
    sendfile on;
    keepalive_timeout 65;
    client_max_body_size 100M;
    access_log /var/log/nginx/access.log;
    error_log /var/log/nginx/error.log;
    server {
        listen 80 default_server;
        server_name _;
        return 444;
    }
    include /etc/nginx/conf.d/*.conf;
}
NGINXCONF
    ok "Nginx config created."
  fi

  if [ ! -f "$NGINX_DIR/docker-compose.yml" ]; then
    if [ "$SSL_ENABLED" == "true" ]; then
      cat > "$NGINX_DIR/docker-compose.yml" <<'DCOMPOSE'
services:
  nginx-proxy:
    image: nginx:alpine
    container_name: mostech-nginx-proxy
    restart: always
    ports:
      - "80:80"
      - "443:443"
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - ./nginx.conf:/etc/nginx/nginx.conf:ro
      - ./conf.d:/etc/nginx/conf.d:ro
      - ./ssl:/etc/letsencrypt:ro
DCOMPOSE
    else
      cat > "$NGINX_DIR/docker-compose.yml" <<'DCOMPOSE'
services:
  nginx-proxy:
    image: nginx:alpine
    container_name: mostech-nginx-proxy
    restart: always
    ports:
      - "80:80"
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - ./nginx.conf:/etc/nginx/nginx.conf:ro
      - ./conf.d:/etc/nginx/conf.d:ro
DCOMPOSE
    fi
    ok "Nginx compose created."
  fi

  local nginx_running
  nginx_running=$(docker ps -q -f name=mostech-nginx-proxy)
  if [ -z "$nginx_running" ]; then
    step "Starting Nginx..."
    (cd "$NGINX_DIR" && $DOCKER_COMPOSE up -d)
    log_action "NGINX" "Nginx started"
    ok "Nginx running."
  else
    ok "Nginx already running."
  fi
}

reload_nginx() {
  local nginx_running
  nginx_running=$(docker ps -q -f name=mostech-nginx-proxy)
  if [ -n "$nginx_running" ]; then
    if ! docker exec mostech-nginx-proxy nginx -s reload 2>/dev/null; then
      warn "Nginx reload gagal. Cek config dengan: docker exec mostech-nginx-proxy nginx -t"
    fi
  fi
}

generate_nginx_conf() {
  local instance_name="$1" port_ui="$2" port_cwmp="$3" port_nbi="$4" port_fs="$5"
  load_config
  [ -z "$BASE_DOMAIN" ] && return

  if [ "$SSL_ENABLED" == "true" ]; then
    cat > "$NGINX_CONF_DIR/${instance_name}.conf" <<EOF
server {
    listen 80;
    server_name acs-${instance_name}.${BASE_DOMAIN};
    return 301 https://\$server_name\$request_uri;
}
server {
    listen 443 ssl;
    server_name acs-${instance_name}.${BASE_DOMAIN};
    ssl_certificate /etc/letsencrypt/live/${BASE_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${BASE_DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;
    location / {
        proxy_pass http://host.docker.internal:${port_ui};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
server {
    listen 80;
    server_name cwmp-${instance_name}.${BASE_DOMAIN};
    location / {
        proxy_pass http://host.docker.internal:${port_cwmp};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
server {
    listen 80;
    server_name nbi-${instance_name}.${BASE_DOMAIN};
    location / {
        proxy_pass http://host.docker.internal:${port_nbi};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
server {
    listen 80;
    server_name fs-${instance_name}.${BASE_DOMAIN};
    location / {
        proxy_pass http://host.docker.internal:${port_fs};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
  else
    cat > "$NGINX_CONF_DIR/${instance_name}.conf" <<EOF
server {
    listen 80;
    server_name acs-${instance_name}.${BASE_DOMAIN};
    location / {
        proxy_pass http://host.docker.internal:${port_ui};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
server {
    listen 80;
    server_name cwmp-${instance_name}.${BASE_DOMAIN};
    location / {
        proxy_pass http://host.docker.internal:${port_cwmp};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
server {
    listen 80;
    server_name nbi-${instance_name}.${BASE_DOMAIN};
    location / {
        proxy_pass http://host.docker.internal:${port_nbi};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
server {
    listen 80;
    server_name fs-${instance_name}.${BASE_DOMAIN};
    location / {
        proxy_pass http://host.docker.internal:${port_fs};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
  fi
  reload_nginx
  log_action "NGINX" "Proxy config for '$instance_name' created"
}

remove_nginx_conf() {
  local instance_name="$1"
  [ -f "$NGINX_CONF_DIR/${instance_name}.conf" ] && {
    rm -f "$NGINX_CONF_DIR/${instance_name}.conf"
    reload_nginx
    log_action "NGINX" "Proxy config for '$instance_name' removed"
  }
}

regenerate_all_nginx_confs() {
  step "Regenerating proxy configs..."
  shopt -s nullglob
  local DIRS=("$INSTANCES_DIR"/*/)
  shopt -u nullglob
  for dir in "${DIRS[@]}"; do
    local name=$(basename "$dir")
    local cf="$dir/docker-compose.yml"
    if [ -f "$cf" ]; then
      local p_cwmp p_nbi p_fs p_ui
      p_cwmp=$(grep -A1 'genieacs-cwmp' "$cf" | grep -oP '\d+(?=:7547)' | head -1)
      p_nbi=$(grep -A1 'genieacs-nbi' "$cf" | grep -oP '\d+(?=:7557)' | head -1)
      p_fs=$(grep -A1 'genieacs-fs' "$cf" | grep -oP '\d+(?=:7567)' | head -1)
      p_ui=$(grep -A1 'genieacs-ui' "$cf" | grep -oP '\d+(?=:3000)' | head -1)
      [ -n "$p_ui" ] && generate_nginx_conf "$name" "$p_ui" "$p_cwmp" "$p_nbi" "$p_fs" && ok "$name"
      local panel_ports pp po
      if panel_ports=$(get_panel_ports "$name"); then
        read -r pp po <<< "$panel_ports"
        write_panel_nginx_conf "$name" "$pp" "$po" && ok "$name (panel)"
      fi
    fi
  done
  generate_panel_remote_nginx_conf
  reload_nginx
}

# ╔══════════════════════════════════════╗
# ║       PARAMETER RESTORE              ║
# ╚══════════════════════════════════════╝

restore_parameters() {
  local instance_name="$1"
  local version="$2"
  local mongo_container="${instance_name}-mongodb-1"

  if [ ! -d "$PARAM_DIR" ]; then
    warn "Parameter directory not found: $PARAM_DIR"
    return 1
  fi

  # Latest (v1.3) has rewritten UI — config.bson UI entries are incompatible
  local collections=()
  local bson_files=()

  if [ "$version" == "stable" ]; then
    collections=("config" "virtualParameters" "presets" "provisions")
    bson_files=("config.bson" "virtualParameters.bson" "presets.bson" "provisions.bson")
    info "Stable detected → restoring all 4 collections (termasuk UI config)."
  else
    collections=("virtualParameters" "presets" "provisions")
    bson_files=("virtualParameters.bson" "presets.bson" "provisions.bson")
    warn "Latest detected → skip config.bson (UI v1.3 tidak kompatibel dengan v1.2 config)."
    info "Restoring 3 collections (virtualParams, presets, provisions)."
  fi

  step "Copying parameter files to MongoDB container..."
  docker cp "$PARAM_DIR" "${mongo_container}:/tmp/parameter" 2>/dev/null
  if [ $? -ne 0 ]; then
    err "Failed to copy files to container."
    return 1
  fi

  local i=0
  local success=0
  for col in "${collections[@]}"; do
    local bson="${bson_files[$i]}"
    step "Restoring $col..."
    docker exec "${mongo_container}" mongorestore \
      --db genieacs --collection "$col" --drop \
      "/tmp/parameter/$bson" 2>/dev/null
    if [ $? -eq 0 ]; then
      ok "$col"
      ((success++))
    else
      err "Failed: $col"
    fi
    ((i++))
  done

  # Cleanup
  docker exec "${mongo_container}" rm -rf /tmp/parameter 2>/dev/null

  if [ $success -eq ${#collections[@]} ]; then
    log_action "RESTORE" "Parameters restored for '$instance_name' ver=$version ($success/${#collections[@]} collections)"
    ok "Parameters restored (${W}${success}/${#collections[@]} collections${N})."
  else
    warn "Partial restore: $success/${#collections[@]} collections."
    log_action "RESTORE" "PARTIAL restore for '$instance_name' ($success/${#collections[@]})"
  fi
}

update_provision_acs_url() {
  local instance_name="$1"
  local acs_url="$2"
  local mongo_container="${instance_name}-mongodb-1"

  step "Updating ACS URL in provisions to ${W}$acs_url${N}..."

  # Write temp JS file for MongoDB
  local tmp_js="${MANAGER_DIR}/.tmp_update_url.js"
  cat > "$tmp_js" <<JSEOF
var newUrl = "${acs_url}";
db.provisions.find().forEach(function(doc) {
  if (doc.script && doc.script.indexOf('const url = "http://') !== -1) {
    var newScript = doc.script.replace(/const url = "http:\/\/[^"]+";/, 'const url = "' + newUrl + '";');
    db.provisions.updateOne({_id: doc._id}, {\$set: {script: newScript}});
    print("Updated: " + doc._id);
  }
});
JSEOF

  docker cp "$tmp_js" "${mongo_container}:/tmp/update_url.js" 2>/dev/null
  local result
  result=$(docker exec "${mongo_container}" mongo --quiet genieacs /tmp/update_url.js 2>/dev/null)
  local exit_code=$?

  # Cleanup
  docker exec "${mongo_container}" rm -f /tmp/update_url.js 2>/dev/null
  rm -f "$tmp_js"

  if [ $exit_code -eq 0 ] && [ -n "$result" ]; then
    ok "ACS URL updated: ${W}$acs_url${N}"
    echo -e "  ${D}$result${N}"
    log_action "PROVISION" "ACS URL updated to $acs_url (instance: $instance_name)"
  else
    warn "Gagal update ACS URL otomatis. Update manual via GenieACS UI."
  fi
}

# ╔══════════════════════════════════════╗
# ║            SKYGENPANEL               ║
# ╚══════════════════════════════════════╝
# One SkyGenPanel container per instance, defined in
# instances/<name>/docker-compose.override.yml (auto-merged by Compose),
# connected to the instance NBI via the compose network.

panel_source_ready() {
  [ -f "$PANEL_SRC_DIR/Dockerfile" ] && [ -f "$PANEL_SRC_DIR/backend/package.json" ]
}

panel_image_exists() {
  docker image inspect "$PANEL_IMAGE" >/dev/null 2>&1
}

instance_has_panel() {
  local f="$INSTANCES_DIR/$1/docker-compose.override.yml"
  [ -f "$f" ] && grep -q "$PANEL_IMAGE" "$f"
}

setup_panel_source() {
  load_config
  header "SKYGENPANEL SOURCE"
  info "Repo: ${W}$PANEL_REPO${N} (branch: ${W}$PANEL_BRANCH${N})"

  if [ -d "$PANEL_SRC_DIR/.git" ]; then
    step "Updating SkyGenPanel source..."
    git -C "$PANEL_SRC_DIR" remote set-url origin "$PANEL_REPO" >/dev/null 2>&1
    if git -C "$PANEL_SRC_DIR" fetch --depth 1 origin "$PANEL_BRANCH" &&
       git -C "$PANEL_SRC_DIR" reset --hard FETCH_HEAD >/dev/null 2>&1; then
      ok "Source updated: ${W}$(git -C "$PANEL_SRC_DIR" log -1 --format='%h %s' 2>/dev/null)${N}"
      log_action "PANEL" "Source updated ($PANEL_REPO @ $PANEL_BRANCH)"
      return 0
    fi
    warn "Fetch gagal, mencoba re-clone bersih..."
    rm -rf "$PANEL_SRC_DIR"
  fi

  if [ -e "$PANEL_SRC_DIR" ]; then
    err "Folder $PANEL_SRC_DIR sudah ada tapi bukan git repository."
    info "Hapus/rename folder tersebut lalu ulangi."
    return 1
  fi

  step "Cloning SkyGenPanel..."
  git clone --depth 1 -b "$PANEL_BRANCH" "$PANEL_REPO" "$PANEL_SRC_DIR" 2>&1 | tail -1
  if panel_source_ready; then
    ok "SkyGenPanel source cloned!"
    log_action "PANEL" "Source cloned ($PANEL_REPO @ $PANEL_BRANCH)"
    return 0
  fi
  err "Clone failed!"
  return 1
}

set_panel_repo() {
  header "SKYGENPANEL REPOSITORY"
  load_config
  info "Repo  : ${W}$PANEL_REPO${N}"
  info "Branch: ${W}$PANEL_BRANCH${N}"
  local new_repo new_branch
  read -p "$(echo -e "${B}►${N} Repo URL baru (Enter = tetap): ")" new_repo
  read -p "$(echo -e "${B}►${N} Branch baru (Enter = tetap): ")" new_branch

  if [ -n "$new_repo" ]; then
    if [ "$new_repo" == "default" ]; then
      PANEL_REPO="$DEFAULT_PANEL_REPO"
    elif [[ ! "$new_repo" =~ ^(https?://|git@|ssh://)[A-Za-z0-9@:/._~+-]+$ ]]; then
      err "Format repo URL tidak valid! Harus diawali https:// atau git@"
      info "Contoh: $DEFAULT_PANEL_REPO"
      return
    else
      PANEL_REPO="$new_repo"
    fi
  fi
  if [ -n "$new_branch" ]; then
    if [[ ! "$new_branch" =~ ^[A-Za-z0-9._/-]+$ ]]; then
      err "Format branch tidak valid!"; return
    fi
    PANEL_BRANCH="$new_branch"
  fi
  save_config
  log_action "PANEL" "Repo set to $PANEL_REPO @ $PANEL_BRANCH"
  ok "Disimpan. Jalankan 'Clone / Update SkyGenPanel' untuk menerapkan."
}

build_panel_image() {
  if ! panel_source_ready; then
    err "Source SkyGenPanel belum tersedia!"
    info "Jalankan: ${W}Services & Settings → Setup Source → Clone / Update SkyGenPanel${N}"
    return 1
  fi

  # Ensure backend/scripts is copied before `npm ci --omit=dev` so the
  # package.json postinstall (`node scripts/install-cli.js`) can find it.
  if [ -f "$PANEL_SRC_DIR/Dockerfile" ] && ! grep -q "COPY backend/scripts" "$PANEL_SRC_DIR/Dockerfile"; then
    sed -i '/COPY backend\/package\*\.json \.\//a COPY backend/scripts ./scripts' "$PANEL_SRC_DIR/Dockerfile"
  fi

  # Ensure seed.js reads GENIEACS_URL from env if the upstream repo has not been updated yet.
  local seed_file="$PANEL_SRC_DIR/backend/src/config/seed.js"
  if [ -f "$seed_file" ] && ! grep -q "process.env.GENIEACS_URL" "$seed_file"; then
    sed -i "s/genieAcsUrl: '',/genieAcsUrl: process.env.GENIEACS_URL || '',/" "$seed_file"
  fi

  # Exclude GACS-Farm instance subdomains (panel-*, portal-*, acs-*, cwmp-*, nbi-*, fs-*)
  # from RemoteProxyService so setting remoteProxyBaseDomain never hijacks the panel URL.
  local proxy_file="$PANEL_SRC_DIR/backend/src/services/remoteProxyService.js"
  if [ -f "$proxy_file" ] && ! grep -q "RESERVED_SUBDOMAIN_PREFIXES" "$proxy_file"; then
    sed -i "s/RESERVED_SUBDOMAINS.has(sub)/RESERVED_SUBDOMAINS.has(sub) || \/^\\(panel\|portal\|acs\|cwmp\|nbi\|fs\\)-\/i.test(sub)/g" "$proxy_file"
  fi

  # Remove any accidentally tracked local database or .env from build context.
  rm -rf "$PANEL_SRC_DIR/backend/data" "$PANEL_SRC_DIR/backend/.env"

  step "Building image ${W}$PANEL_IMAGE${N} (bisa beberapa menit)..."
  if docker build -t "$PANEL_IMAGE" "$PANEL_SRC_DIR"; then
    ok "Image ${W}$PANEL_IMAGE${N} built."
    log_action "PANEL" "Image built ($PANEL_IMAGE)"
    return 0
  fi
  err "Build image SkyGenPanel gagal."
  log_action "PANEL" "FAILED - image build"
  return 1
}

ensure_panel_image() {
  panel_image_exists && return 0
  if ! panel_source_ready; then
    local ans
    read -p "$(echo -e "${Y}?${N} Source SkyGenPanel belum ada. Clone sekarang? (Y/n): ")" ans
    [[ "$ans" =~ ^[nN]$ ]] && return 1
    setup_panel_source || return 1
  fi
  build_panel_image
}

generate_secret() {
  if command -v openssl &>/dev/null; then
    openssl rand -hex 48
  else
    head -c 48 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

write_panel_env() {
  local name="$1"
  local env_file="$INSTANCES_DIR/$name/.panel.env"
  # Never overwrite: changing JWT_SECRET invalidates sessions and makes
  # encrypted customer WiFi credentials unreadable.
  [ -f "$env_file" ] && return 0
  (
    umask 077
    cat > "$env_file" <<EOF
# SkyGenPanel secrets for instance '${name}' - generated by GACS-Farm.
# JANGAN diubah/dihapus: mengubah JWT_SECRET membuat sesi hangus dan
# password WiFi pelanggan yang terenkripsi tidak bisa dibaca lagi.
JWT_SECRET=$(generate_secret)
PORTAL_JWT_SECRET=$(generate_secret)
EOF
  )
}

get_panel_ports() {
  local f="$INSTANCES_DIR/$1/docker-compose.override.yml"
  [ -f "$f" ] || return 1
  local pp po
  pp=$(grep -oE '[0-9]+:5890' "$f" | head -1 | cut -d: -f1)
  po=$(grep -oE '[0-9]+:5891' "$f" | head -1 | cut -d: -f1)
  [ -n "$pp" ] && [ -n "$po" ] || return 1
  echo "$pp $po"
}

write_panel_override() {
  local name="$1" port_panel="$2" port_portal="$3"
  load_config

  local cors="http://localhost:${port_panel}"
  local sch="http"
  local remote_enabled="false"
  if [ -n "$BASE_DOMAIN" ]; then
    [ "$SSL_ENABLED" == "true" ] && sch="https"
    cors="${sch}://panel-${name}.${BASE_DOMAIN},${sch}://portal-${name}.${BASE_DOMAIN}"
    remote_enabled="true"
  fi

  cat > "$INSTANCES_DIR/$name/docker-compose.override.yml" <<EOF
# Generated by GACS-Farm - SkyGenPanel for instance '${name}'.
# Docker Compose merges this file automatically with docker-compose.yml.
services:
  panel:
    image: ${PANEL_IMAGE}
    restart: always
    env_file: .panel.env
    environment:
      - APP_ENV=production
      - APP_HOST=0.0.0.0
      - PORTAL_HOST=0.0.0.0
      - APP_PORT=5890
      - PORTAL_PORT=5891
      - TRUST_PROXY=1
      - DATA_DIR=/var/lib/skygenpanel
      - INSTANCE_NAME=${name}
      - GENIEACS_URL=http://genieacs-nbi:7557
      - REMOTE_PROXY_ENABLED=${remote_enabled}
      - REMOTE_PROXY_BASE_DOMAIN=${BASE_DOMAIN}
      - REMOTE_PROXY_SCHEME=${sch}
      - CORS_ORIGINS=${cors}
    volumes:
      - panel-data:/var/lib/skygenpanel
    ports:
      - "${port_panel}:5890"
      - "${port_portal}:5891"
    networks:
      - genieacs-net
    depends_on:
      - genieacs-nbi

volumes:
  panel-data:
EOF
}

write_panel_nginx_conf() {
  local name="$1" port_panel="$2" port_portal="$3"
  load_config
  [ -z "$BASE_DOMAIN" ] && return 0

  # "<name>.panel.conf": dots are not allowed in instance names, so this
  # can never collide with another instance's "<name>.conf".
  # Only exact panel-<name> and portal-<name> server_names live here;
  # wildcard Remote ONU routing (*.BASE_DOMAIN -> <SN>-<instance>) is handled
  # centrally by 00-panel.remote.conf via Nginx `map` so wildcard server_name
  # never overrides regex rules across multiple instances.
  local conf="$NGINX_CONF_DIR/${name}.panel.conf"
  : > "$conf"

  local pair sub port sname
  for pair in "panel-${name}:${port_panel}" "portal-${name}:${port_portal}"; do
    sub="${pair%:*}"
    port="${pair##*:}"
    sname="${sub}.${BASE_DOMAIN}"
    if [ "$SSL_ENABLED" == "true" ]; then
      cat >> "$conf" <<EOF
server {
    listen 80;
    server_name ${sname};
    return 301 https://\$host\$request_uri;
}
server {
    listen 443 ssl;
    server_name ${sname};
    ssl_certificate /etc/letsencrypt/live/${BASE_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${BASE_DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;
    location / {
        proxy_pass http://host.docker.internal:${port};
        proxy_http_version 1.1;
        proxy_read_timeout 120s;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$panel_forwarded_proto;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$panel_connection_upgrade;
    }
}
EOF
    else
      cat >> "$conf" <<EOF
server {
    listen 80;
    server_name ${sname};
    location / {
        proxy_pass http://host.docker.internal:${port};
        proxy_http_version 1.1;
        proxy_read_timeout 120s;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$panel_forwarded_proto;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$panel_connection_upgrade;
    }
}
EOF
    fi
  done
  log_action "NGINX" "Panel proxy config for '$name' created"
}

generate_panel_remote_nginx_conf() {
  local exclude_name="${1:-}"
  local router_conf="$NGINX_CONF_DIR/00-panel.remote.conf"
  load_config

  if [ -z "$BASE_DOMAIN" ]; then
    rm -f "$router_conf"
    return 0
  fi

  shopt -s nullglob
  local DIRS=("$INSTANCES_DIR"/*/)
  shopt -u nullglob

  local entries=()
  local dir inst panel_ports pp po
  for dir in "${DIRS[@]}"; do
    inst=$(basename "$dir")
    [ -n "$exclude_name" ] && [ "$inst" == "$exclude_name" ] && continue
    if panel_ports=$(get_panel_ports "$inst"); then
      read -r pp po <<< "$panel_ports"
      entries+=("${#inst} ${inst} ${pp}")

      # Auto-migrate legacy per-instance *.panel.conf that still contains a
      # wildcard (*.BASE_DOMAIN) or regex server_name so it cannot shadow
      # 00-panel.remote.conf.
      local inst_conf="$NGINX_CONF_DIR/${inst}.panel.conf"
      if [ -f "$inst_conf" ] && grep -qE "(\*\.${BASE_DOMAIN//./\\.}|~\^)" "$inst_conf" 2>/dev/null; then
        write_panel_nginx_conf "$inst" "$pp" "$po"
      fi
    fi
  done

  if [ ${#entries[@]} -eq 0 ]; then
    rm -f "$router_conf"
    return 0
  fi

  # Sort longest instance name first so suffix '-my-inst' matches before '-inst'
  local sorted_entries
  sorted_entries=$(printf '%s\n' "${entries[@]}" | sort -rn -k1,1)

  local domain_lower="${BASE_DOMAIN,,}"
  local escaped_domain="${domain_lower//./\\.}"

  local upstreams_block=""
  local map_entries=""
  local idx=0
  local _len inst_name inst_port inst_lower upstream_name
  while read -r _len inst_name inst_port; do
    [ -z "$inst_name" ] && continue
    ((++idx))
    inst_lower="${inst_name,,}"
    upstream_name="gacs_panel_${idx}"
    upstreams_block+="upstream ${upstream_name} {
    # instance: ${inst_name}
    server host.docker.internal:${inst_port};
}
"
    map_entries+="    \"~*^[^.]+-${inst_lower}\\.${escaped_domain}\$\" ${upstream_name};
"
  done <<< "$sorted_entries"

  cat > "$router_conf" <<EOF
# Auto-generated by GACS-Farm - SkyGenPanel Multi-Instance Wildcard Remote ONU Router.
# Routes <SerialNumber>-<instance>.${BASE_DOMAIN} to the matching instance's SkyGenPanel.

map \$http_x_forwarded_proto \$panel_forwarded_proto {
    default \$http_x_forwarded_proto;
    ""      \$scheme;
}

map \$http_upgrade \$panel_connection_upgrade {
    default upgrade;
    ""      "";
}

${upstreams_block}
map \$host \$panel_remote_upstream {
    default "";
${map_entries}}
EOF

  if [ "$SSL_ENABLED" == "true" ]; then
    cat >> "$router_conf" <<EOF
server {
    listen 80;
    server_name *.${BASE_DOMAIN};
    return 301 https://\$host\$request_uri;
}
server {
    listen 443 ssl;
    server_name *.${BASE_DOMAIN};
    ssl_certificate /etc/letsencrypt/live/${BASE_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${BASE_DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;
    location / {
        if (\$panel_remote_upstream = "") {
            return 444;
        }
        proxy_pass http://\$panel_remote_upstream;
        proxy_http_version 1.1;
        proxy_read_timeout 120s;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$panel_forwarded_proto;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$panel_connection_upgrade;
    }
}
EOF
  else
    cat >> "$router_conf" <<EOF
server {
    listen 80;
    server_name *.${BASE_DOMAIN};
    location / {
        if (\$panel_remote_upstream = "") {
            return 444;
        }
        proxy_pass http://\$panel_remote_upstream;
        proxy_http_version 1.1;
        proxy_read_timeout 120s;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$panel_forwarded_proto;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$panel_connection_upgrade;
    }
}
EOF
  fi

  log_action "NGINX" "Panel wildcard remote router updated (${idx} instance(s))"
}

generate_panel_nginx_conf() {
  local name="$1" port_panel="$2" port_portal="$3"
  write_panel_nginx_conf "$name" "$port_panel" "$port_portal"
  generate_panel_remote_nginx_conf
  reload_nginx
}

remove_panel_nginx_conf() {
  local name="$1"
  if [ -f "$NGINX_CONF_DIR/${name}.panel.conf" ]; then
    rm -f "$NGINX_CONF_DIR/${name}.panel.conf"
    log_action "NGINX" "Panel proxy config for '$name' removed"
  fi
  generate_panel_remote_nginx_conf "$name"
  reload_nginx
}

regenerate_panel_nginx_confs() {
  header "SYNC NGINX PANEL PROXY"
  load_config
  if [ -z "$BASE_DOMAIN" ]; then
    err "BASE_DOMAIN belum dikonfigurasi."
    return 1
  fi

  shopt -s nullglob
  local DIRS=("$INSTANCES_DIR"/*/)
  shopt -u nullglob

  local count=0
  local dir inst panel_ports pp po
  for dir in "${DIRS[@]}"; do
    inst=$(basename "$dir")
    if panel_ports=$(get_panel_ports "$inst"); then
      read -r pp po <<< "$panel_ports"
      write_panel_nginx_conf "$inst" "$pp" "$po"
      ok "$inst (panel=:$pp, portal=:$po)"
      ((++count))
    fi
  done

  generate_panel_remote_nginx_conf
  reload_nginx

  if [ "$count" -gt 0 ]; then
    ok "Nginx panel & wildcard remote ONU router disinkronkan untuk ${W}${count}${N} instance."
  else
    info "Tidak ada instance dengan SkyGenPanel. Router wildcard dibersihkan."
  fi
}

deploy_panel() {
  local name="$1"
  local dir="$INSTANCES_DIR/$name"
  [ -f "$dir/docker-compose.yml" ] || { err "Instance '$name' tidak ditemukan."; return 1; }

  if ! ensure_panel_image; then
    err "Image SkyGenPanel tidak tersedia, panel dilewati."
    return 1
  fi

  local ports port_panel port_portal
  if ports=$(get_panel_ports "$name"); then
    read -r port_panel port_portal <<< "$ports"
  else
    step "Allocating panel ports..."
    port_panel=$(get_random_free_port)
    port_portal=$(get_random_free_port)
    while [ "$port_portal" == "$port_panel" ]; do port_portal=$(get_random_free_port); done
  fi

  write_panel_env "$name"
  write_panel_override "$name" "$port_panel" "$port_portal"

  step "Starting SkyGenPanel container..."
  if ! (cd "$dir" && $DOCKER_COMPOSE up -d --force-recreate --no-deps panel); then
    err "Gagal menjalankan container SkyGenPanel."
    log_action "PANEL" "FAILED - deploy for '$name'"
    return 1
  fi

  # Ensure Docker containers (panel Remote Proxy & GenieACS CWMP summon) can
  # reach ONU private subnets over L2TP ppp+ interfaces via MASQUERADE.
  if [ -n "$FW_CMD" ]; then
    $FW_CMD -t nat -C POSTROUTING -o ppp+ -j MASQUERADE 2>/dev/null || $FW_CMD -t nat -A POSTROUTING -o ppp+ -j MASQUERADE 2>/dev/null
    $FW_CMD -C FORWARD -o ppp+ -j ACCEPT 2>/dev/null || $FW_CMD -I FORWARD 1 -o ppp+ -j ACCEPT 2>/dev/null
    $FW_CMD -C FORWARD -i ppp+ -j ACCEPT 2>/dev/null || $FW_CMD -I FORWARD 1 -i ppp+ -j ACCEPT 2>/dev/null
    fw_save
  fi

  generate_panel_nginx_conf "$name" "$port_panel" "$port_portal"
  log_action "PANEL" "Deployed for '$name' | PANEL=$port_panel PORTAL=$port_portal"
  ok "SkyGenPanel '${W}$name${N}' running (panel=:${W}$port_panel${N}, portal=:${W}$port_portal${N})."
  return 0
}

show_panel_info() {
  local name="$1" ports pp po
  ports=$(get_panel_ports "$name") || return 0
  read -r pp po <<< "$ports"
  load_config
  if [ -n "$BASE_DOMAIN" ]; then
    local sch="http"
    [ "$SSL_ENABLED" == "true" ] && sch="https"
    echo -e "  ${C}Panel${N}   : ${W}${sch}://panel-${name}.${BASE_DOMAIN}${N}"
    echo -e "  ${C}Portal${N}  : ${W}${sch}://portal-${name}.${BASE_DOMAIN}${N}"
  fi
  echo -e "  ${D}Panel direct: PANEL=:$pp | PORTAL=:$po${N}"
  echo -e "  ${D}Buka panel → buat akun admin pertama (setup wizard).${N}"
  echo -e "  ${D}GenieACS URL (otomatis): http://genieacs-nbi:7557${N}"
}

remove_panel() {
  local name="$1"
  local dir="$INSTANCES_DIR/$name"

  warn "Ini akan menghapus SkyGenPanel '${W}$name${N}' beserta datanya (akun, mapping, pelanggan)!"
  local confirm
  read -p "$(echo -e "${R}✘${N} Ketik ${W}$name${N} untuk konfirmasi: ")" confirm
  [ "$confirm" != "$name" ] && { warn "Cancelled."; return; }

  step "Stopping & removing panel container..."
  (cd "$dir" && $DOCKER_COMPOSE rm -s -f panel >/dev/null 2>&1)

  local project vols
  project=$(echo "$name" | tr '[:upper:]' '[:lower:]')
  vols=$(docker volume ls -q --filter "label=com.docker.compose.project=${project}" --filter "label=com.docker.compose.volume=panel-data")
  [ -n "$vols" ] && docker volume rm $vols >/dev/null 2>&1

  rm -f "$dir/docker-compose.override.yml" "$dir/.panel.env"
  remove_panel_nginx_conf "$name"
  log_action "PANEL" "Removed from '$name'"
  ok "SkyGenPanel removed from '$name'."
}

update_all_panels() {
  header "UPDATE SKYGENPANEL"
  setup_panel_source || return
  build_panel_image || return

  shopt -s nullglob
  local DIRS=("$INSTANCES_DIR"/*/)
  shopt -u nullglob
  local count=0
  for dir in "${DIRS[@]}"; do
    local name
    name=$(basename "$dir")
    if instance_has_panel "$name"; then
      step "Recreating panel '${W}$name${N}'..."
      deploy_panel "$name" && ((count++))
    fi
  done
  ok "Panel updated on ${W}$count${N} instance(s)."
  info "Image lama (dangling) bisa dibersihkan dengan: ${W}docker image prune${N}"
}

manage_panel_menu() {
  while true; do
    clear
    header "SKYGENPANEL"
    local src_label img_label
    panel_source_ready && src_label="${G}Ready${N}" || src_label="${R}Missing${N}"
    panel_image_exists && img_label="${G}Built${N}" || img_label="${D}None${N}"
    echo -e "  ${D}Source:${N} $src_label  │  ${D}Image:${N} $img_label"
    divider
    echo -e "  ${C}▸${N} ${W}1${N}  ➕  Add / Redeploy panel ke instance"
    echo -e "  ${C}▸${N} ${W}2${N}  🔄  Update panel (pull source + rebuild + recreate semua)"
    echo -e "  ${C}▸${N} ${W}3${N}  ℹ️   Show panel info"
    echo -e "  ${C}▸${N} ${W}4${N}  🗑️   Remove panel dari instance"
    echo -e "  ${C}▸${N} ${W}5${N}  🌐  Sync Nginx Proxy & Wildcard Remote ONU"
    echo -e "  ${C}▸${N} ${W}0${N}  ↩️   Back"
    divider
    local choice
    read -p "$(echo -e "${B}►${N} Pilihan: ")" choice

    case $choice in
      1)
        header "ADD SKYGENPANEL"
        if list_instances && select_instance "Pilih nomor instance:"; then
          instance_has_panel "$SELECTED_INSTANCE" && info "Instance sudah punya panel → redeploy (data & port tetap)."
          if deploy_panel "$SELECTED_INSTANCE"; then
            divider
            show_panel_info "$SELECTED_INSTANCE"
          fi
        fi
        ;;
      2) update_all_panels ;;
      3)
        header "PANEL INFO"
        if list_instances && select_instance "Pilih nomor instance:"; then
          if instance_has_panel "$SELECTED_INSTANCE"; then
            show_panel_info "$SELECTED_INSTANCE"
          else
            warn "Instance '$SELECTED_INSTANCE' belum punya panel."
          fi
        fi
        ;;
      4)
        header "REMOVE SKYGENPANEL"
        if list_instances && select_instance "Pilih nomor instance:"; then
          if instance_has_panel "$SELECTED_INSTANCE"; then
            remove_panel "$SELECTED_INSTANCE"
          else
            warn "Instance '$SELECTED_INSTANCE' belum punya panel."
          fi
        fi
        ;;
      5) regenerate_panel_nginx_confs ;;
      0) return ;;
      *) err "Invalid option." ;;
    esac
    echo ""; read -p "$(echo -e "${D}Press Enter to continue...${N}")"
  done
}

# ╔══════════════════════════════════════╗
# ║         INSTALL INSTANCE             ║
# ╚══════════════════════════════════════╝

install_instance() {
  header "INSTALL NEW INSTANCE"
  read -p "$(echo -e "${B}►${N} Nama instance (alfabet/angka/strip): ")" INSTANCE_NAME

  if [[ ! "$INSTANCE_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    err "Nama tidak valid!"; return
  fi
  if [ -d "$INSTANCES_DIR/$INSTANCE_NAME" ]; then
    err "Instance '$INSTANCE_NAME' sudah ada!"; return
  fi

  echo -e "\n${W}Pilih versi GenieACS:${N}"
  echo "  1. Stable (v1.2) — Production ready"
  echo "  2. Latest (v1.3.0-dev) — Experimental"
  read -p "$(echo -e "${B}►${N} Pilihan (1/2): ")" VERSION_CHOICE

  case "$VERSION_CHOICE" in
    1) VERSION="stable" ;;
    2) VERSION="latest" ;;
    *) err "Pilihan tidak valid!"; return ;;
  esac

  # Check source exists
  if [ ! -f "$SOURCE_DIR/$VERSION/package.json" ]; then
    err "Source GenieACS '$VERSION' belum tersedia!"
    info "Jalankan: ${W}Services & Settings → Setup GenieACS Source${N}"
    return
  fi

  step "Allocating ports..."
  PORT_CWMP=$(get_random_free_port)
  PORT_NBI=$(get_random_free_port)
  PORT_FS=$(get_random_free_port)
  PORT_UI=$(get_random_free_port)
  ok "Ports: CWMP=${W}$PORT_CWMP${N} | NBI=${W}$PORT_NBI${N} | FS=${W}$PORT_FS${N} | UI=${W}$PORT_UI${N}"

  TARGET_DIR="$INSTANCES_DIR/$INSTANCE_NAME"
  mkdir -p "$TARGET_DIR"

  cat > "$TARGET_DIR/docker-compose.yml" <<EOF
services:
  mongodb:
    image: mongo:4.4
    restart: always
    volumes:
      - mongo-data:/data/db
    networks:
      - genieacs-net

  genieacs-cwmp:
    build:
      context: ../../source/${VERSION}
      dockerfile: ../deploy/${VERSION}/Dockerfile
    restart: always
    environment:
      - GENIEACS_MONGODB_CONNECTION_URL=mongodb://mongodb:27017/genieacs
    ports:
      - "${PORT_CWMP}:7547"
    networks:
      - genieacs-net
    depends_on:
      - mongodb
    command: ./dist/bin/genieacs-cwmp

  genieacs-nbi:
    build:
      context: ../../source/${VERSION}
      dockerfile: ../deploy/${VERSION}/Dockerfile
    restart: always
    environment:
      - GENIEACS_MONGODB_CONNECTION_URL=mongodb://mongodb:27017/genieacs
    ports:
      - "${PORT_NBI}:7557"
    networks:
      - genieacs-net
    depends_on:
      - mongodb
    command: ./dist/bin/genieacs-nbi

  genieacs-fs:
    build:
      context: ../../source/${VERSION}
      dockerfile: ../deploy/${VERSION}/Dockerfile
    restart: always
    environment:
      - GENIEACS_MONGODB_CONNECTION_URL=mongodb://mongodb:27017/genieacs
    ports:
      - "${PORT_FS}:7567"
    networks:
      - genieacs-net
    depends_on:
      - mongodb
    command: ./dist/bin/genieacs-fs

  genieacs-ui:
    build:
      context: ../../source/${VERSION}
      dockerfile: ../deploy/${VERSION}/Dockerfile
    restart: always
    environment:
      - GENIEACS_MONGODB_CONNECTION_URL=mongodb://mongodb:27017/genieacs
      - GENIEACS_UI_JWT_SECRET=super_secret_${INSTANCE_NAME}
    ports:
      - "${PORT_UI}:3000"
    networks:
      - genieacs-net
    depends_on:
      - mongodb
    command: ./dist/bin/genieacs-ui

volumes:
  mongo-data:

networks:
  genieacs-net:
EOF

  step "Building & starting containers..."
  log_action "INSTALL" "START - '$INSTANCE_NAME' ver=$VERSION | CWMP=$PORT_CWMP NBI=$PORT_NBI FS=$PORT_FS UI=$PORT_UI"
  (cd "$TARGET_DIR" && $DOCKER_COMPOSE up -d --build)

  generate_nginx_conf "$INSTANCE_NAME" "$PORT_UI" "$PORT_CWMP" "$PORT_NBI" "$PORT_FS"

  # --- L2TP Auto User Creation ---
  local L2TP_USER_PASS="" L2TP_USER_IP="" ONU_SUBNET=""
  if check_l2tp_installed; then
    step "Creating L2TP user for this instance..."
    L2TP_USER_PASS=$(generate_random_password 12)
    L2TP_USER_IP=$(get_next_l2tp_ip)

    if [ -n "$L2TP_USER_IP" ]; then
      create_l2tp_user "$INSTANCE_NAME" "$L2TP_USER_PASS" "$L2TP_USER_IP"
      ok "L2TP user '${W}$INSTANCE_NAME${N}' created."

      # --- ONU Subnet Route ---
      echo ""
      info "Agar ACS bisa manage ONU (summon/push), perlu route ke subnet ONU."
      read -p "$(echo -e "${B}►${N} Subnet ONU di MikroTik ini (contoh: 10.50.0.0/16): ")" ONU_SUBNET
      if [[ -n "$ONU_SUBNET" && "$ONU_SUBNET" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
        add_onu_route "$ONU_SUBNET" "$L2TP_USER_IP" "$INSTANCE_NAME"
        setup_route_persistence
      elif [ -n "$ONU_SUBNET" ]; then
        err "Format subnet tidak valid! Contoh: 10.50.0.0/16"
        info "Anda bisa tambahkan manual nanti: ip route add <subnet> via $L2TP_USER_IP"
      else
        info "Skipped. Tambahkan manual nanti jika diperlukan."
      fi
    else
      warn "No available L2TP IPs. Skipped."
    fi
  fi

  # --- Parameter Restore ---
  local ACS_URL="http://${L2TP_LOCAL_IP}:${PORT_CWMP}"
  if [ -d "$PARAM_DIR" ]; then
    echo ""
    read -p "$(echo -e "${Y}?${N} Restore parameter preset (virtual params, UI config)? (y/n): ")" DO_RESTORE
    if [[ "$DO_RESTORE" == "y" || "$DO_RESTORE" == "Y" ]]; then
      restore_parameters "$INSTANCE_NAME" "$VERSION"
      # Auto-update ACS URL in provisions to match this instance
      update_provision_acs_url "$INSTANCE_NAME" "$ACS_URL"
    else
      info "Skipped parameter restore."
    fi
  fi

  # --- SkyGenPanel ---
  local PANEL_OK=""
  echo ""
  read -p "$(echo -e "${Y}?${N} Deploy SkyGenPanel (panel operator + portal pelanggan) untuk instance ini? (Y/n): ")" DO_PANEL
  if [[ ! "$DO_PANEL" =~ ^[nN]$ ]]; then
    deploy_panel "$INSTANCE_NAME" && PANEL_OK="1"
  else
    info "Skipped SkyGenPanel. Bisa ditambahkan nanti via Manage Instance → SkyGenPanel."
  fi

  log_action "INSTALL" "DONE - '$INSTANCE_NAME' deployed"

  divider
  echo -e "${G}  ✔ Instance '${W}$INSTANCE_NAME${G}' ready! (${VERSION})${N}"
  divider

  load_config
  if [ -n "$BASE_DOMAIN" ]; then
    echo ""
    if [ "$SSL_ENABLED" == "true" ]; then
      echo -e "  ${C}Web UI${N}  : ${W}https://acs-${INSTANCE_NAME}.${BASE_DOMAIN}${N}"
    else
      echo -e "  ${C}Web UI${N}  : ${W}http://acs-${INSTANCE_NAME}.${BASE_DOMAIN}${N}"
    fi
    echo -e "  ${C}CWMP${N}    : http://cwmp-${INSTANCE_NAME}.${BASE_DOMAIN}"
    echo -e "  ${C}NBI${N}     : http://nbi-${INSTANCE_NAME}.${BASE_DOMAIN}"
    echo -e "  ${C}FS${N}      : http://fs-${INSTANCE_NAME}.${BASE_DOMAIN}"
  fi

  echo -e "\n  ${D}Direct access:${N}"
  echo -e "  ${D}UI=:$PORT_UI | CWMP=:$PORT_CWMP | NBI=:$PORT_NBI | FS=:$PORT_FS${N}"

  if [ -n "$PANEL_OK" ]; then
    echo ""
    divider
    echo -e "  ${C}SkyGenPanel:${N}"
    show_panel_info "$INSTANCE_NAME"
  fi

  # --- L2TP Info ---
  if [ -n "$L2TP_USER_PASS" ] && [ -n "$L2TP_USER_IP" ]; then
    local PUBLIC_IP=$(get_public_ip)
    echo ""
    divider
    echo -e "  ${C}L2TP VPN Connection:${N}"
    echo -e "  ${D}Server${N}   : ${W}$PUBLIC_IP${N}"
    echo -e "  ${D}Username${N} : ${W}$INSTANCE_NAME${N}"
    echo -e "  ${D}Password${N} : ${W}$L2TP_USER_PASS${N}"
    echo -e "  ${D}Client IP${N}: ${W}$L2TP_USER_IP${N}"
    [ -n "$ONU_SUBNET" ] && echo -e "  ${D}ONU Subnet${N}: ${W}$ONU_SUBNET${N}"
    echo ""
    echo -e "  ${Y}ACS URL (set di ONU):${N}"
    echo -e "  ${W}http://${L2TP_LOCAL_IP}:${PORT_CWMP}${N}"
    echo ""
    echo -e "  ${Y}Konfigurasi MikroTik:${N}"
    echo -e "  ${D}1.${N} Buat L2TP Client (server: $PUBLIC_IP, user: $INSTANCE_NAME, pass: $L2TP_USER_PASS)"
    echo -e "  ${D}2.${N} ${R}JANGAN${N} pakai masquerade di L2TP interface"
    echo -e "  ${D}3.${N} Pastikan IP forwarding aktif di MikroTik"
    echo ""
    echo -e "  ${Y}Script MikroTik (copy-paste ke terminal MikroTik):${N}"
    echo ""
    echo -e "  ${D}# 1. Buat L2TP Client${N}"
    echo -e "  ${W}/interface l2tp-client add name=Tunnel_GenieACS_Mostech connect-to=$PUBLIC_IP user=$INSTANCE_NAME password=$L2TP_USER_PASS disabled=no${N}"
    echo ""
    echo -e "  ${D}# 2. Firewall: Allow L2TP forward (POSISI PALING ATAS!)${N}"
    echo -e "  ${W}/ip firewall filter add chain=forward in-interface=Tunnel_GenieACS_Mostech action=accept comment=\"Allow L2TP to LAN - By Mostech\" place-before=0${N}"
    echo -e "  ${W}/ip firewall filter add chain=forward out-interface=Tunnel_GenieACS_Mostech action=accept comment=\"Allow LAN to L2TP - By Mostech\" place-before=1${N}"
  fi

  divider
}

# ╔══════════════════════════════════════╗
# ║     LIST, SELECT & OPERATIONS        ║
# ╚══════════════════════════════════════╝

INSTANCE_LIST=()

list_instances() {
  shopt -s nullglob
  local DIRS=("$INSTANCES_DIR"/*/)
  shopt -u nullglob
  INSTANCE_LIST=()

  if [ ${#DIRS[@]} -eq 0 ]; then
    info "Belum ada instance terpasang."; return 1
  fi

  echo -e "${W}Instances:${N}"
  local i=1
  for dir in "${DIRS[@]}"; do
    local name=$(basename "$dir")
    local running=$(cd "$dir" 2>/dev/null && $DOCKER_COMPOSE ps --status running -q 2>/dev/null | wc -l)
    local panel_tag=""
    instance_has_panel "$name" && panel_tag=" ${C}[panel]${N}"
    if [ "$running" -gt 0 ]; then
      echo -e "  ${W}$i.${N} $name ${G}(${running} containers running)${N}${panel_tag}"
    else
      echo -e "  ${W}$i.${N} $name ${D}(stopped)${N}${panel_tag}"
    fi
    INSTANCE_LIST+=("$name")
    ((i++))
  done
  return 0
}

select_instance() {
  local prompt="$1"
  read -p "$(echo -e "${B}►${N} $prompt ")" SELECTION
  if [[ ! "$SELECTION" =~ ^[0-9]+$ ]] || [ "$SELECTION" -lt 1 ] || [ "$SELECTION" -gt ${#INSTANCE_LIST[@]} ]; then
    err "Nomor tidak valid."; return 1
  fi
  SELECTED_INSTANCE="${INSTANCE_LIST[$((SELECTION-1))]}"
  return 0
}

monitor_instance() {
  header "MONITOR RESOURCES"
  if ! list_instances; then return; fi
  if ! select_instance "Pilih nomor instance:"; then return; fi

  local INSTANCE_NAME="$SELECTED_INSTANCE"
  local containers=$(docker ps --filter "label=com.docker.compose.project=${INSTANCE_NAME}" -q)
  if [ -z "$containers" ]; then
    warn "Instance '$INSTANCE_NAME' tidak punya container aktif."; return
  fi
  info "Monitoring ${W}$INSTANCE_NAME${N} — press ${W}Ctrl+C${N} to exit"
  docker stats --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.NetIO}}" $containers
}

pause_instance() {
  header "PAUSE / UNPAUSE"
  if ! list_instances; then return; fi
  if ! select_instance "Pilih nomor instance:"; then return; fi

  local INSTANCE_NAME="$SELECTED_INSTANCE"
  local TARGET_DIR="$INSTANCES_DIR/$INSTANCE_NAME"

  echo -e "  1. ${Y}Pause${N}  (freeze)"
  echo -e "  2. ${G}Unpause${N} (resume)"
  read -p "$(echo -e "${B}►${N} Action (1/2): ")" ACTION

  cd "$TARGET_DIR" || return
  if [ "$ACTION" == "1" ]; then
    $DOCKER_COMPOSE pause
    log_action "PAUSE" "'$INSTANCE_NAME' paused"
    ok "$INSTANCE_NAME paused."
  elif [ "$ACTION" == "2" ]; then
    $DOCKER_COMPOSE unpause
    log_action "UNPAUSE" "'$INSTANCE_NAME' resumed"
    ok "$INSTANCE_NAME resumed."
  else
    warn "Cancelled."
  fi
}

restart_instance_services() {
  local instance_name="$1"
  local mode="${2:-all}"
  local target_dir="$INSTANCES_DIR/$instance_name"

  if [ ! -f "$target_dir/docker-compose.yml" ]; then
    err "File docker-compose.yml untuk instance '$instance_name' tidak ditemukan."
    return 1
  fi

  local label=""
  local services=()
  case "$mode" in
    all)
      label="all services"
      ;;
    genieacs)
      label="genieacs services"
      services=(genieacs-cwmp genieacs-nbi genieacs-fs genieacs-ui)
      ;;
    panel)
      if ! instance_has_panel "$instance_name"; then
        warn "Instance '$instance_name' belum punya SkyGenPanel."
        return 1
      fi
      label="panel"
      services=(panel)
      ;;
    recreate)
      label="recreate"
      ;;
    *)
      err "Mode restart tidak valid: $mode"
      return 1
      ;;
  esac

  if [ "$mode" == "recreate" ]; then
    step "Recreating containers for '${W}$instance_name${N}' (data tetap aman)..."
    if (cd "$target_dir" && $DOCKER_COMPOSE down && $DOCKER_COMPOSE up -d); then
      local running
      running=$(cd "$target_dir" 2>/dev/null && $DOCKER_COMPOSE ps --status running -q 2>/dev/null | wc -l | tr -d ' ')
      log_action "RESTART" "'$instance_name' recreated (down & up)"
      ok "Instance '${W}$instance_name${N}' berhasil di-recreate (${running} containers running)."
      return 0
    else
      log_action "RESTART" "FAILED - '$instance_name' (recreate)"
      err "Gagal recreate instance '${W}$instance_name${N}'."
      return 1
    fi
  fi

  # Unpause first if any target containers are currently paused
  local paused
  paused=$(cd "$target_dir" 2>/dev/null && $DOCKER_COMPOSE ps --status paused -q "${services[@]}" 2>/dev/null)
  if [ -n "$paused" ]; then
    step "Unpausing containers for '${W}$instance_name${N}'..."
    (cd "$target_dir" && $DOCKER_COMPOSE unpause "${services[@]}" >/dev/null 2>&1)
  fi

  step "Restarting '${W}$instance_name${N}' (${label})..."
  local existing
  existing=$(cd "$target_dir" 2>/dev/null && $DOCKER_COMPOSE ps -a -q "${services[@]}" 2>/dev/null)
  local cmd_ok=0
  if [ -z "$existing" ]; then
    info "Container belum berjalan/dibuat, menjalankan service..."
    (cd "$target_dir" && $DOCKER_COMPOSE up -d "${services[@]}") && cmd_ok=1
  else
    (cd "$target_dir" && $DOCKER_COMPOSE restart "${services[@]}") && cmd_ok=1
  fi

  if [ "$cmd_ok" -eq 1 ]; then
    local running
    running=$(cd "$target_dir" 2>/dev/null && $DOCKER_COMPOSE ps --status running -q 2>/dev/null | wc -l | tr -d ' ')
    log_action "RESTART" "'$instance_name' restarted ($label)"
    ok "Instance '${W}$instance_name${N}' berhasil di-restart (${label}, ${running} containers running)."
    return 0
  else
    log_action "RESTART" "FAILED - '$instance_name' ($label)"
    err "Gagal restart instance '${W}$instance_name${N}' (${label})."
    return 1
  fi
}

restart_instance() {
  header "RESTART INSTANCE"
  if ! list_instances; then return; fi

  echo ""
  local SELECTION
  read -p "$(echo -e "${B}►${N} Pilih nomor instance (atau '${W}all${N}' untuk semua, '${W}0${N}' untuk batal): ")" SELECTION

  if [[ -z "$SELECTION" || "$SELECTION" == "0" ]]; then
    warn "Cancelled."
    return
  fi

  if [[ "$SELECTION" =~ ^[aA][lL][lL]$ ]]; then
    local total=${#INSTANCE_LIST[@]}
    local CONFIRM
    read -p "$(echo -e "${Y}?${N} Restart semua (${W}${total}${N}) instance? (y/n): ")" CONFIRM
    if [[ ! "$CONFIRM" =~ ^[yY]$ ]]; then
      warn "Cancelled."
      return
    fi

    local ok_count=0 fail_count=0 inst
    for inst in "${INSTANCE_LIST[@]}"; do
      if restart_instance_services "$inst" "all"; then
        ((++ok_count))
      else
        ((++fail_count))
      fi
    done

    divider
    if [ "$fail_count" -eq 0 ]; then
      ok "Semua instance berhasil di-restart (${W}${ok_count}/${total}${N})."
    else
      warn "Selesai: ${W}${ok_count}/${total}${N} berhasil, ${R}${fail_count}${N} gagal."
    fi
    return
  fi

  if [[ ! "$SELECTION" =~ ^[0-9]+$ ]] || [ "$SELECTION" -lt 1 ] || [ "$SELECTION" -gt ${#INSTANCE_LIST[@]} ]; then
    err "Nomor tidak valid."
    return
  fi

  local INSTANCE_NAME="${INSTANCE_LIST[$((SELECTION-1))]}"
  local has_panel=0
  instance_has_panel "$INSTANCE_NAME" && has_panel=1

  echo ""
  echo -e "${W}Mode restart untuk '${C}${INSTANCE_NAME}${W}':${N}"
  if [ "$has_panel" -eq 1 ]; then
    echo -e "  ${W}1.${N} Restart semua service (GenieACS + MongoDB + SkyGenPanel) ${D}[default]${N}"
    echo -e "  ${W}2.${N} Restart GenieACS saja (cwmp, nbi, fs, ui)"
    echo -e "  ${W}3.${N} Restart SkyGenPanel saja (panel)"
    echo -e "  ${W}4.${N} Recreate container (down & up -d, data tetap aman)"
    echo -e "  ${W}0.${N} Batal"
  else
    echo -e "  ${W}1.${N} Restart semua service (GenieACS + MongoDB) ${D}[default]${N}"
    echo -e "  ${W}2.${N} Restart GenieACS saja (cwmp, nbi, fs, ui)"
    echo -e "  ${W}3.${N} Recreate container (down & up -d, data tetap aman)"
    echo -e "  ${W}0.${N} Batal"
  fi

  local MODE_CHOICE
  read -p "$(echo -e "${B}►${N} Pilihan [1]: ")" MODE_CHOICE
  MODE_CHOICE="${MODE_CHOICE:-1}"

  if [ "$has_panel" -eq 1 ]; then
    case "$MODE_CHOICE" in
      1) restart_instance_services "$INSTANCE_NAME" "all" ;;
      2) restart_instance_services "$INSTANCE_NAME" "genieacs" ;;
      3) restart_instance_services "$INSTANCE_NAME" "panel" ;;
      4) restart_instance_services "$INSTANCE_NAME" "recreate" ;;
      0) warn "Cancelled." ;;
      *) err "Pilihan tidak valid." ;;
    esac
  else
    case "$MODE_CHOICE" in
      1) restart_instance_services "$INSTANCE_NAME" "all" ;;
      2) restart_instance_services "$INSTANCE_NAME" "genieacs" ;;
      3) restart_instance_services "$INSTANCE_NAME" "recreate" ;;
      0) warn "Cancelled." ;;
      *) err "Pilihan tidak valid." ;;
    esac
  fi
}

# ╔══════════════════════════════════════╗
# ║            UNINSTALL                 ║
# ╚══════════════════════════════════════╝

uninstall_instance() {
  header "UNINSTALL INSTANCE"
  if ! list_instances; then return; fi
  if ! select_instance "Pilih nomor instance untuk dihapus:"; then return; fi

  local INSTANCE_NAME="$SELECTED_INSTANCE"
  local TARGET_DIR="$INSTANCES_DIR/$INSTANCE_NAME"

  echo ""
  warn "Ini akan menghapus ${W}$INSTANCE_NAME${N} beserta seluruh database-nya!"
  read -p "$(echo -e "${R}✘${N} Ketik ${W}$INSTANCE_NAME${N} untuk konfirmasi: ")" CONFIRM

  if [ "$CONFIRM" == "$INSTANCE_NAME" ]; then
    # Delete ONU route if exists
    if [ -f "$TARGET_DIR/.onu_subnet" ]; then
      step "Removing ONU route..."
      remove_onu_route "$INSTANCE_NAME"
    fi

    # Delete L2TP user if exists
    if check_l2tp_installed && l2tp_user_exists "$INSTANCE_NAME"; then
      step "Removing L2TP user '$INSTANCE_NAME'..."
      delete_l2tp_user "$INSTANCE_NAME"
      ok "L2TP user removed."
    fi

    step "Removing containers, images, volumes..."
    cd "$TARGET_DIR" || return
    # --rmi local: removes the per-instance GenieACS images but keeps the
    # shared SkyGenPanel image used by other instances.
    $DOCKER_COMPOSE down -v --rmi local
    cd /
    remove_nginx_conf "$INSTANCE_NAME"
    remove_panel_nginx_conf "$INSTANCE_NAME"
    rm -rf "$TARGET_DIR"
    log_action "UNINSTALL" "'$INSTANCE_NAME' fully removed"
    ok "$INSTANCE_NAME deleted."
  else
    warn "Cancelled. Input tidak cocok."
  fi
}

# ╔══════════════════════════════════════╗
# ║             VIEW LOGS                ║
# ╚══════════════════════════════════════╝

view_logs() {
  header "ACTIVITY LOG"
  if [ ! -f "$LOG_FILE" ]; then
    info "Belum ada log."; return
  fi

  local total_lines
  total_lines=$(wc -l < "$LOG_FILE")
  info "Total: ${W}$total_lines${N} entries"
  echo ""
  echo "  1. Last 20 entries"
  echo "  2. Last 50 entries"
  echo "  3. All entries"
  echo "  4. Search by keyword"
  read -p "$(echo -e "${B}►${N} Pilihan (1-4): ")" LOG_CHOICE

  case $LOG_CHOICE in
    1) divider; tail -n 20 "$LOG_FILE" ;;
    2) divider; tail -n 50 "$LOG_FILE" ;;
    3) divider; cat "$LOG_FILE" ;;
    4)
      read -p "$(echo -e "${B}►${N} Keyword: ")" KEYWORD
      divider
      grep -i --color=always "$KEYWORD" "$LOG_FILE" || info "No results."
      ;;
    *) warn "Invalid." ;;
  esac
}

# ╔══════════════════════════════════════╗
# ║       INSTANCE MANAGEMENT MENU       ║
# ╚══════════════════════════════════════╝

manage_instance_menu() {
  while true; do
    clear
    header "MANAGE INSTANCES"

    local instance_count
    instance_count=$(count_instances)
    echo -e "  ${D}Total instances:${N} ${W}$instance_count${N}"
    divider

    echo -e "  ${C}▸${N} ${W}1${N}  🆕  Install New Instance"
    echo -e "  ${C}▸${N} ${W}2${N}  📊  Monitor Resources"
    echo -e "  ${C}▸${N} ${W}3${N}  ⏸️   Pause / Unpause"
    echo -e "  ${C}▸${N} ${W}4${N}  🗑️   Uninstall Instance"
    echo -e "  ${C}▸${N} ${W}5${N}  🖥️   SkyGenPanel (Add / Update / Remove)"
    echo -e "  ${C}▸${N} ${W}6${N}  🔄  Restart Instance"
    echo -e "  ${C}▸${N} ${W}0${N}  ↩️   Back"
    divider
    read -p "$(echo -e "${B}►${N} Pilihan: ")" INST_MENU

    case $INST_MENU in
      1) install_instance ;;
      2) monitor_instance ;;
      3) pause_instance ;;
      4) uninstall_instance ;;
      5) manage_panel_menu; continue ;;
      6) restart_instance ;;
      0) return ;;
      *) err "Invalid option." ;;
    esac

    [ "$INST_MENU" != "2" ] && { echo ""; read -p "$(echo -e "${D}Press Enter to continue...${N}")"; }
  done
}

# ╔══════════════════════════════════════╗
# ║          SERVICES MENU               ║
# ╚══════════════════════════════════════╝

# --- Setup GenieACS Source ---
setup_genieacs_source() {
  header "SETUP GENIEACS SOURCE"
  load_config

  local stable_ok="${R}Missing${N}"
  local latest_ok="${R}Missing${N}"
  local panel_ok="${R}Missing${N}"
  [ -f "$SOURCE_DIR/stable/package.json" ] && stable_ok="${G}Ready${N}"
  [ -f "$SOURCE_DIR/latest/package.json" ] && latest_ok="${G}Ready${N}"
  panel_source_ready && panel_ok="${G}Ready${N}"

  echo ""
  echo -e "  ${D}Stable (v1.2):${N} $stable_ok"
  echo -e "  ${D}Latest (v1.3):${N} $latest_ok"
  echo -e "  ${D}SkyGenPanel :${N} $panel_ok  ${D}($PANEL_REPO @ $PANEL_BRANCH)${N}"
  divider

  echo -e "  ${W}1.${N} Clone Stable (v1.2)"
  echo -e "  ${W}2.${N} Clone Latest (v1.3-dev)"
  echo -e "  ${W}3.${N} Clone Both"
  echo -e "  ${W}4.${N} Clone / Update SkyGenPanel (+ build image)"
  echo -e "  ${W}5.${N} Set SkyGenPanel repo / branch"
  echo -e "  ${W}0.${N} Back"
  divider
  read -p "$(echo -e "${B}►${N} Pilihan: ")" SRC_CHOICE

  case $SRC_CHOICE in
    1|3)
      if [ -f "$SOURCE_DIR/stable/package.json" ]; then
        info "Stable sudah ada, skip."
      else
        step "Cloning GenieACS stable (v1.2)..."
        git clone --depth 1 -b v1.2 https://github.com/genieacs/genieacs.git "$SOURCE_DIR/stable" 2>&1 | tail -1
        [ -f "$SOURCE_DIR/stable/package.json" ] && ok "Stable cloned!" || err "Clone failed!"
      fi
      ;;&
    2|3)
      if [ -f "$SOURCE_DIR/latest/package.json" ]; then
        info "Latest sudah ada, skip."
      else
        step "Cloning GenieACS latest..."
        git clone --depth 1 https://github.com/genieacs/genieacs.git "$SOURCE_DIR/latest" 2>&1 | tail -1
        [ -f "$SOURCE_DIR/latest/package.json" ] && ok "Latest cloned!" || err "Clone failed!"
      fi
      ;;
    4)
      if setup_panel_source && build_panel_image; then
        if ls "$INSTANCES_DIR"/*/docker-compose.override.yml >/dev/null 2>&1; then
          read -p "$(echo -e "${Y}?${N} Recreate panel di semua instance dengan image baru? (y/n): ")" RECREATE
          if [[ "$RECREATE" =~ ^[yY]$ ]]; then
            for dir in "$INSTANCES_DIR"/*/; do
              local n
              n=$(basename "$dir")
              instance_has_panel "$n" && deploy_panel "$n"
            done
          fi
        fi
      fi
      ;;
    5) set_panel_repo ;;
    0) return ;;
    *) [[ "$SRC_CHOICE" =~ ^[13]$ ]] || err "Invalid." ;;
  esac
}

services_menu() {
  while true; do
    clear
    header "SERVICES & SETTINGS"

    local l2tp_status nginx_status certbot_status
    check_l2tp_installed && l2tp_status="${G}Active${N}" || l2tp_status="${D}Off${N}"
    [ -n "$(docker ps -q -f name=mostech-nginx-proxy 2>/dev/null)" ] && \
      nginx_status="${G}Active${N}" || nginx_status="${D}Off${N}"
    docker image inspect certbot/dns-cloudflare >/dev/null 2>&1 && \
      certbot_status="${G}Ready${N}" || certbot_status="${D}Off${N}"

    local stable_label latest_label
    [ -f "$SOURCE_DIR/stable/package.json" ] && stable_label="${G}Ready${N}" || stable_label="${R}Missing${N}"
    [ -f "$SOURCE_DIR/latest/package.json" ] && latest_label="${G}Ready${N}" || latest_label="${R}Missing${N}"

    load_config
    echo ""
    echo -e "  ${D}L2TP:${N} $l2tp_status  │  ${D}Nginx:${N} $nginx_status  │  ${D}Certbot:${N} $certbot_status"
    echo -e "  ${D}Domain:${N} ${W}${BASE_DOMAIN:-none}${N}  │  ${D}SSL:${N} $([ "$SSL_ENABLED" == "true" ] && echo -e "${G}Active${N}" || echo -e "${D}Off${N}")"
    echo -e "  ${D}Source Stable:${N} $stable_label  │  ${D}Source Latest:${N} $latest_label"
    local panel_src_label panel_img_label
    panel_source_ready && panel_src_label="${G}Ready${N}" || panel_src_label="${R}Missing${N}"
    panel_image_exists && panel_img_label="${G}Built${N}" || panel_img_label="${D}None${N}"
    echo -e "  ${D}Panel Source:${N} $panel_src_label  │  ${D}Panel Image:${N} $panel_img_label"
    divider

    echo -e "  ${C}▸${N} ${W}1${N}  🌐  Setup Domain & SSL"
    echo -e "  ${C}▸${N} ${W}2${N}  📥  Install Services"
    echo -e "  ${C}▸${N} ${W}3${N}  📤  Uninstall Services"
    echo -e "  ${C}▸${N} ${W}4${N}  📦  Setup Source (GenieACS & SkyGenPanel)"
    echo -e "  ${C}▸${N} ${W}0${N}  ↩️   Back"
    divider
    read -p "$(echo -e "${B}►${N} Pilihan: ")" SVC_MENU

    case $SVC_MENU in
      1) setup_domain ;;
      2) services_install_menu ;;
      3) services_uninstall_menu ;;
      4) setup_genieacs_source ;;
      0) return ;;
      *) err "Invalid option." ;;
    esac

    echo ""; read -p "$(echo -e "${D}Press Enter to continue...${N}")"
  done
}

# ╔══════════════════════════════════════╗
# ║            MAIN MENU                 ║
# ╚══════════════════════════════════════╝

show_menu() {
  clear
  load_config

  local instance_count
  instance_count=$(count_instances)

  local l2tp_label docker_label ssl_label
  check_l2tp_installed && l2tp_label="${G}● Active${N}" || l2tp_label="${R}○ Off${N}"
  command -v docker &>/dev/null && docker info &>/dev/null 2>&1 && docker_label="${G}● Active${N}" || docker_label="${R}○ Off${N}"
  [ "$SSL_ENABLED" == "true" ] && ssl_label="${G}● Active${N}" || ssl_label="${D}○ Off${N}"

  echo ""
  echo -e "${C}   ██████╗  █████╗  ██████╗███████╗${N}"
  echo -e "${C}  ██╔════╝ ██╔══██╗██╔════╝██╔════╝${N}"
  echo -e "${C}  ██║  ███╗███████║██║     ███████╗${N}"
  echo -e "${C}  ██║   ██║██╔══██║██║     ╚════██║${N}"
  echo -e "${C}  ╚██████╔╝██║  ██║╚██████╗███████║${N}"
  echo -e "${C}   ╚═════╝ ╚═╝  ╚═╝ ╚═════╝╚══════╝${N}"
  echo -e "${D}  GenieACS Multi-Instance Orchestrator ${VERSION_TAG}${N}"
  echo -e "${D}  By Mostech — github.com/safrinnetwork${N}"
  echo ""
  echo -e "${C}  ┌──────────────────────────────────┐${N}"
  echo -e "${C}  │${N}  ${D}Domain${N}     ${W}${BASE_DOMAIN:-none}${N}"
  echo -e "${C}  │${N}  ${D}SSL${N}        $ssl_label"
  echo -e "${C}  │${N}  ${D}L2TP${N}       $l2tp_label"
  echo -e "${C}  │${N}  ${D}Docker${N}     $docker_label"
  echo -e "${C}  │${N}  ${D}Instances${N}  ${W}$instance_count${N}"
  echo -e "${C}  └──────────────────────────────────┘${N}"
  echo ""
  echo -e "  ${C}▸${N} ${W}1${N}  📦  Manage Instance"
  echo -e "  ${C}▸${N} ${W}2${N}  📋  View Activity Log"
  echo -e "  ${C}▸${N} ${W}3${N}  ⚙️   Services & Settings"
  echo -e "  ${C}▸${N} ${W}0${N}  🚪  Exit"
  echo ""
  divider
}

# Restore ONU routes on start
restore_onu_routes

log_action "SYSTEM" "Manager started"
while true; do
  show_menu
  read -p "$(echo -e "${B}►${N} Menu: ")" MENU

  case $MENU in
    1) manage_instance_menu ;;
    2) view_logs ;;
    3) services_menu ;;
    0) log_action "SYSTEM" "Manager closed"; echo -e "\n${G}Goodbye!${N}"; exit 0 ;;
    *) err "Invalid option." ;;
  esac

  [ "$MENU" == "2" ] && { echo ""; read -p "$(echo -e "${D}Press Enter to continue...${N}")"; }
done
