#!/usr/bin/env bash

# ==============================================================================
# MicroWARP + Xray Routing & SSH-WS Transparent Bridge Manager
# Compatible: Ubuntu 22.04/24.04, Debian 11/12, AlmaLinux 8/9, Rocky Linux 8/9
# ==============================================================================

WARP_DIR="/opt/microwarp"
CONTAINER_NAME="microwarp"
SOCKS_PORT="1080"
[[ -f /opt/microwarp/port.conf ]] && source /opt/microwarp/port.conf

BW_SCRIPT="/usr/local/sbin/limit-microwarp-bw.sh"
BW_CONF="/opt/microwarp/bw.conf"
CUSTOM_DOMAINS_FILE="/opt/microwarp/custom_domains.list"
XRAY_CFG="/etc/xray/config.json"

SSH_BRIDGE_PORT="12345"
SSH_BRIDGE_TAG="ssh-ws"
SSH_BRIDGE_SVC="/etc/systemd/system/ssh-xray-bridge.service"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

ask_tty() {
  local prompt="$1"
  local varname="$2"
  local input=""
  printf "%b" "$prompt" >/dev/tty
  IFS= read -r input </dev/tty || true
  input=$(printf '%s' "$input" | tr -d '\r\n')
  printf -v "$varname" '%s' "$input"
}

pause() {
  echo ""
  local _dummy=""
  ask_tty "Tekan [Enter] untuk kembali ke menu..." _dummy
  clear
}

check_root() {
  if [[ $EUID -ne 0 ]]; then
    clear
    echo -e "${RED}Error: Jalankan skrip ini sebagai root!${NC}"
    exit 1
  fi
}

calc_25_resources() {
  local total_ram_mb total_cpu
  total_ram_mb=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)
  RAM_LIMIT_MB=$(( total_ram_mb / 4 ))
  [[ "$RAM_LIMIT_MB" -lt 64 ]] && RAM_LIMIT_MB=64

  total_cpu=$(nproc 2>/dev/null || echo 1)
  CPU_LIMIT=$(awk -v c="$total_cpu" 'BEGIN { val = c * 0.25; if (val < 0.25) val = 0.25; printf "%.2f", val }')
}

install_dependencies() {
  if command -v dnf >/dev/null 2>&1; then
    dnf install -y iproute curl jq util-linux nftables iptables iptables-nft 2>/dev/null || true
    if ! command -v docker >/dev/null 2>&1; then
      echo -e "${YELLOW}[*] Menginstal Docker di AlmaLinux / Rocky Linux...${NC}"
      dnf install -y dnf-plugins-core
      dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
      dnf install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
      systemctl enable --now docker
    fi
    if ! modprobe wireguard 2>/dev/null; then
      dnf install -y epel-release elrepo-release 2>/dev/null || true
      dnf install -y kmod-wireguard 2>/dev/null || true
      modprobe wireguard 2>/dev/null || true
    fi
  elif command -v apt-get >/dev/null 2>&1; then
    apt-get update -y
    apt-get install -y iproute2 curl jq util-linux nftables iptables
    if ! command -v docker >/dev/null 2>&1; then
      echo -e "${YELLOW}[*] Menginstal Docker di Ubuntu / Debian...${NC}"
      apt-get install -y docker.io docker-compose-v2 2>/dev/null || apt-get install -y docker.io docker-compose
      systemctl enable --now docker
    fi
    modprobe wireguard 2>/dev/null || true
  fi
}

setup_bw_limiter() {
  local rate="${1:-125mbit}"
  mkdir -p "$WARP_DIR"
  echo "RATE=\"${rate}\"" > "$BW_CONF"

  tee "$BW_SCRIPT" >/dev/null <<'EOS'
#!/usr/bin/env bash
set -euo pipefail
RATE="125mbit"
[[ -f /opt/microwarp/bw.conf ]] && source /opt/microwarp/bw.conf
BURST="1mb"
LATENCY="50ms"

PID=$(docker inspect -f '{{.State.Pid}}' microwarp 2>/dev/null || true)
[[ -z "$PID" || "$PID" == "0" ]] && exit 0

for IFACE in eth0 wg0; do
  if nsenter -t "$PID" -n ip link show "$IFACE" >/dev/null 2>&1; then
    nsenter -t "$PID" -n tc qdisc replace dev "$IFACE" root tbf rate "$RATE" burst "$BURST" latency "$LATENCY"
  fi
done
EOS
  chmod +x "$BW_SCRIPT"

  tee /etc/systemd/system/microwarp-bw-limit.service >/dev/null <<'EOS'
[Unit]
Description=Apply bandwidth limit to MicroWARP container
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/limit-microwarp-bw.sh
EOS

  tee /etc/systemd/system/microwarp-bw-limit.timer >/dev/null <<'EOS'
[Unit]
Description=Periodic check for MicroWARP bandwidth limit

[Timer]
OnBootSec=15s
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOS

  systemctl daemon-reload
  systemctl enable --now microwarp-bw-limit.timer >/dev/null 2>&1
  "$BW_SCRIPT" 2>/dev/null || true
}

write_compose() {
  local ram_mb="$1"
  local cpu_val="$2"
  mkdir -p "${WARP_DIR}/data"
  tee "${WARP_DIR}/docker-compose.yml" >/dev/null <<YAML
services:
  microwarp:
    image: ghcr.io/ccbkkb/microwarp:latest
    container_name: ${CONTAINER_NAME}
    restart: always
    mem_limit: ${ram_mb}m
    memswap_limit: ${ram_mb}m
    cpus: "${cpu_val}"
    ports:
      - "127.0.0.1:${SOCKS_PORT}:1080"
    environment:
      - ALLOW_NO_AUTH=1
      - ENABLE_IPV6=0
    volumes:
      - ./data:/etc/wireguard
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    sysctls:
      - net.ipv4.conf.all.src_valid_mark=1
YAML
}

get_warp_status_badge() {
  if ! command -v docker >/dev/null 2>&1; then
    echo -e "${RED}NOT INSTALLED${NC}"
    return
  fi
  local state
  state=$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || echo "missing")
  if [[ "$state" == "true" ]]; then
    local trace
    trace=$(curl -s --max-time 4 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    if echo "$trace" | grep -q "warp=on"; then
      local wip
      wip=$(echo "$trace" | awk -F= '/^ip=/ {print $2}')
      echo -e "${GREEN}ON (WARP Active - ${wip})${NC}"
    else
      echo -e "${YELLOW}CONTAINER UP (Connecting...)${NC}"
    fi
  elif [[ "$state" == "false" ]]; then
    echo -e "${RED}OFF (Stopped)${NC}"
  else
    echo -e "${RED}NOT INSTALLED${NC}"
  fi
}

# ==============================================================================
# SSH-WS -> XRAY TRANSPARENT BRIDGE HELPERS
# Native nftables (AlmaLinux/Rocky 8-9) + iptables-nft fallback (Ubuntu/Debian)
# ==============================================================================
ensure_ipt_tools() {
  if ! command -v nft >/dev/null 2>&1 && ! command -v iptables >/dev/null 2>&1; then
    if command -v dnf >/dev/null 2>&1; then
      dnf install -y nftables iptables iptables-nft 2>/dev/null || true
    elif command -v apt-get >/dev/null 2>&1; then
      apt-get update -y && apt-get install -y nftables iptables
    fi
  fi
}

detect_ipt_bin() {
  if command -v iptables-nft >/dev/null 2>&1 && iptables-nft -t nat -S >/dev/null 2>&1; then
    echo "iptables-nft"
  elif command -v iptables >/dev/null 2>&1 && iptables -t nat -S >/dev/null 2>&1; then
    echo "iptables"
  else
    echo "iptables-legacy"
  fi
}

load_nat_modules() {
  for mod in nf_tables nft_compat nft_redir nf_nat iptable_nat xt_nat xt_owner xt_REDIRECT nf_nat_redirect; do
    modprobe "$mod" 2>/dev/null || true
  done
}

apply_ssh_xray_iptables() {
  ensure_ipt_tools
  load_nat_modules

  # 1. Prioritas utama: Native nftables (stabil di AlmaLinux/Rocky 8-9, anti-reset firewalld)
  if command -v nft >/dev/null 2>&1; then
    nft delete table ip xray_ssh_nat 2>/dev/null || true

    local host_rules=""
    local host_ip
    for host_ip in $(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1); do
      [[ "$host_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && host_rules+="    ip daddr ${host_ip} return"$'\n'
    done

    if nft -f - <<NFT 2>/dev/null; then
table ip xray_ssh_nat {
  chain output {
    type nat hook output priority -100; policy accept;
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } return
${host_rules}    meta l4proto tcp meta skuid 1000-60000 redirect to :${SSH_BRIDGE_PORT}
  }
}
NFT
      return 0
    fi
  fi

  # 2. Fallback: iptables-nft / iptables
  local IPT
  IPT=$(detect_ipt_bin)
  "$IPT" -t nat -N XRAY_SSH 2>/dev/null || "$IPT" -t nat -F XRAY_SSH

  for cidr in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4; do
    "$IPT" -t nat -A XRAY_SSH -d "$cidr" -j RETURN
  done

  local host_ip
  for host_ip in $(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1); do
    [[ -n "$host_ip" ]] && "$IPT" -t nat -A XRAY_SSH -d "${host_ip}/32" -j RETURN
  done

  "$IPT" -t nat -A XRAY_SSH -p tcp -j REDIRECT --to-ports "$SSH_BRIDGE_PORT"

  if ! "$IPT" -t nat -S OUTPUT 2>/dev/null | grep -q -- "-j XRAY_SSH"; then
    "$IPT" -t nat -A OUTPUT -p tcp -m owner --uid-owner 1000-60000 -j XRAY_SSH
  fi
}

remove_ssh_xray_iptables() {
  if command -v nft >/dev/null 2>&1; then
    nft delete table ip xray_ssh_nat 2>/dev/null || true
  fi

  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    firewall-cmd --direct --remove-rule ipv4 nat OUTPUT 0 -p tcp -m owner --uid-owner 1000-60000 -j XRAY_SSH >/dev/null 2>&1 || true
  fi

  local bin
  for bin in iptables iptables-nft iptables-legacy; do
    command -v "$bin" >/dev/null 2>&1 || continue
    while "$bin" -t nat -S OUTPUT 2>/dev/null | grep -q -- "-j XRAY_SSH"; do
      "$bin" -t nat -D OUTPUT -p tcp -m owner --uid-owner 1000-60000 -j XRAY_SSH 2>/dev/null || break
    done
    "$bin" -t nat -F XRAY_SSH 2>/dev/null || true
    "$bin" -t nat -X XRAY_SSH 2>/dev/null || true
  done
}

get_ssh_bridge_status() {
  local fw_ok=0
  local IPT
  IPT=$(detect_ipt_bin)

  if command -v nft >/dev/null 2>&1 && nft list table ip xray_ssh_nat 2>/dev/null | grep -q "redirect to :${SSH_BRIDGE_PORT}"; then
    fw_ok=1
  elif "$IPT" -t nat -S OUTPUT 2>/dev/null | grep -q -- "-j XRAY_SSH"; then
    fw_ok=1
  fi

  if [[ "$fw_ok" -eq 1 ]] && [[ -f "$XRAY_CFG" ]] && jq -e --arg tag "$SSH_BRIDGE_TAG" '.inbounds[]? | select(.tag == $tag)' "$XRAY_CFG" >/dev/null 2>&1; then
    echo "ON"
  else
    echo "OFF"
  fi
}

xray_validate_and_restart() {
  local candidate="$1"
  local backup="$2"
  mv "$candidate" "$XRAY_CFG"
  chmod 600 "$XRAY_CFG" 2>/dev/null || true
  if xray run -test -config "$XRAY_CFG" >/dev/null 2>&1 || xray -test -config "$XRAY_CFG" >/dev/null 2>&1; then
    local do_rst=""
    ask_tty "Config Xray valid. Restart Xray sekarang (jeda 2 dtk background)? (y/n): " do_rst
    if [[ "$do_rst" =~ ^[Yy]$ ]]; then
      nohup bash -c 'sleep 2 && systemctl restart xray' >/dev/null 2>&1 &
      echo -e "${GREEN}[✓] Xray dijadwalkan restart dalam 2 detik (aman dari hang).${NC}"
    else
      echo -e "${YELLOW}[i] Config tersimpan. Terapkan nanti dengan: systemctl restart xray${NC}"
    fi
    return 0
  else
    echo -e "${RED}[✗] Validasi konfigurasi Xray gagal! Mengembalikan backup...${NC}"
    cp -pf "$backup" "$XRAY_CFG"
    return 1
  fi
}

normalize_xray_domain() {
  local raw="$1"
  raw=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | sed -E 's#^[a-z]+://##; s#/.*$##; s/:[0-9]+$//; s/^\*\.//; s/^\.//; s/^[[:space:]]+//; s/[[:space:]]+$//')
  [[ -z "$raw" ]] && return 1
  if [[ "$raw" == geosite:* || "$raw" == domain:* || "$raw" == full:* || "$raw" == regexp:* || "$raw" == keyword:* ]]; then
    printf '%s\n' "$raw"
  else
    printf 'domain:%s\n' "$raw"
  fi
}

ensure_warp_outbound_json() {
  local src="$1"
  local dst="$2"
  jq --argjson sport "$SOCKS_PORT" '
    .outbounds = ([.outbounds[]? | select(.tag != "warp")] + [{
      "tag": "warp",
      "protocol": "socks",
      "settings": { "servers": [{ "address": "127.0.0.1", "port": $sport }] }
    }])
  ' "$src" > "$dst"
}

get_xray_warp_mode() {
  [[ ! -f "$XRAY_CFG" ]] && { echo "NONE"; return; }
  local has_all has_split
  has_all=$(jq -r '[.routing.rules[]? | select(.outboundTag == "warp" and .network == "tcp,udp")] | length' "$XRAY_CFG" 2>/dev/null || echo 0)
  has_split=$(jq -r '[.routing.rules[]? | select(.outboundTag == "warp" and (.domain != null))] | length' "$XRAY_CFG" 2>/dev/null || echo 0)
  if [[ "${has_all:-0}" -gt 0 ]]; then
    echo "ALL"
  elif [[ "${has_split:-0}" -gt 0 ]]; then
    echo "SPLIT"
  else
    echo "NONE"
  fi
}

action_install() {
  clear
  echo -e "${CYAN}${BOLD}=== INSTALL / REINSTALL MICROWARP (Ubuntu/Debian/Alma/Rocky) ===${NC}"
  install_dependencies
  calc_25_resources

  # Deteksi otomatis jika port 1080 sudah dipakai proses lain (misalnya sing-box)
  if ss -tln 2>/dev/null | grep -qE "127\.0\.0\.1:${SOCKS_PORT}\b|0\.0\.0\.0:${SOCKS_PORT}\b|\*:${SOCKS_PORT}\b"; then
    if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER_NAME"; then
      echo -e "${YELLOW}[!] Port 127.0.0.1:${SOCKS_PORT} sudah dipakai proses lain:${NC}"
      ss -tlpn 2>/dev/null | grep ":${SOCKS_PORT}\b" || true
      local new_port=""
      ask_tty "Gunakan port lain untuk MicroWARP [1081]: " new_port
      SOCKS_PORT="${new_port:-1081}"
      mkdir -p "$WARP_DIR"
      echo "SOCKS_PORT=\"${SOCKS_PORT}\"" > "${WARP_DIR}/port.conf"
      echo -e "${GREEN}[✓] Port MicroWARP dipindah ke 127.0.0.1:${SOCKS_PORT}${NC}"
    fi
  fi

  local input_bw=""
  ask_tty "Batas Bandwidth (default 125mbit untuk ~25% link): " input_bw
  input_bw="${input_bw:-125mbit}"

  clear
  echo -e "${CYAN}${BOLD}=== INSTALL / REINSTALL MICROWARP ===${NC}"
  echo -e "${YELLOW}[*] Mengatur limit 25%: RAM=${RAM_LIMIT_MB}MB, CPU=${CPU_LIMIT} core, BW=${input_bw}, Port=${SOCKS_PORT}${NC}"
  write_compose "$RAM_LIMIT_MB" "$CPU_LIMIT"
  cd "$WARP_DIR" && docker compose up -d
  setup_bw_limiter "$input_bw"

  # Sinkronkan port outbound warp di Xray jika sudah terpasang
  if [[ -f "$XRAY_CFG" ]] && jq -e '.outbounds[]? | select(.tag == "warp")' "$XRAY_CFG" >/dev/null 2>&1; then
    local cur_xport
    cur_xport=$(jq -r '.outbounds[]? | select(.tag == "warp") | .settings.servers[0].port // 0' "$XRAY_CFG")
    if [[ "$cur_xport" != "$SOCKS_PORT" ]]; then
      cp -pf "$XRAY_CFG" "${XRAY_CFG}.bak.$(date +%s)"
      jq --argjson sport "$SOCKS_PORT" '
        .outbounds = [.outbounds[]? | if .tag == "warp" then .settings.servers[0].port = $sport else . end]
      ' "$XRAY_CFG" > /tmp/xray_sync_port.json && mv /tmp/xray_sync_port.json "$XRAY_CFG"
      chmod 600 "$XRAY_CFG"
      xray run -test -config "$XRAY_CFG" >/dev/null 2>&1 && nohup bash -c 'sleep 2 && systemctl restart xray' >/dev/null 2>&1 &
    fi
  fi

  echo -e "${YELLOW}[*] Menunggu registrasi WARP (6 detik)...${NC}"
  sleep 6
  "$BW_SCRIPT" 2>/dev/null || true

  local trace_out
  trace_out=$(curl -s --max-time 6 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
  if echo "$trace_out" | grep -q "warp=on"; then
    echo -e "\n${GREEN}[✓] Instalasi berhasil & WARP AKTIF:${NC}"
    echo "$trace_out" | grep -E "warp=|ip=|loc="
  else
    echo -e "\n${RED}[✗] Container gagal jalan atau WARP masih OFF:${NC}"
    echo "$trace_out" | grep -E "warp=|ip=|loc=" || echo "Tidak ada respons dari 127.0.0.1:${SOCKS_PORT}"
  fi
  pause
}

action_restart() {
  clear
  echo -e "${CYAN}${BOLD}=== START / RESTART MICROWARP ===${NC}"
  if [[ ! -f "${WARP_DIR}/docker-compose.yml" ]]; then
    echo -e "${RED}MicroWARP belum terinstal. Pilih menu 1 terlebih dahulu.${NC}"
    pause
    return
  fi
  cd "$WARP_DIR" && docker compose up -d && docker restart "$CONTAINER_NAME"
  sleep 4
  "$BW_SCRIPT" 2>/dev/null || true
  echo -e "${GREEN}[✓] MicroWARP berhasil di-restart.${NC}"
  curl -s --max-time 6 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace | grep -E "warp=|ip=" || true
  pause
}

action_stop() {
  clear
  echo -e "${CYAN}${BOLD}=== STOP MICROWARP ===${NC}"
  docker stop "$CONTAINER_NAME" 2>/dev/null && echo -e "${YELLOW}[!] MicroWARP dihentikan (OFF).${NC}" || echo -e "${RED}Container tidak ditemukan.${NC}"
  pause
}

action_status() {
  clear
  echo -e "${CYAN}${BOLD}=== STATUS & DIAGNOSTIK MICROWARP ===${NC}"
  echo -e "Status Koneksi : $(get_warp_status_badge)"
  echo -e "Endpoint SOCKS : 127.0.0.1:${SOCKS_PORT}"
  echo -e "SSH-WS Bridge  : $(get_ssh_bridge_status)"
  echo ""

  if docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    echo -e "${BOLD}--- Resource Container (Docker Stats) ---${NC}"
    docker stats "$CONTAINER_NAME" --no-stream --format "table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}"
    echo ""

    echo -e "${BOLD}--- Limit Bandwidth (tc qdisc) ---${NC}"
    local pid
    pid=$(docker inspect -f '{{.State.Pid}}' "$CONTAINER_NAME" 2>/dev/null || echo 0)
    if [[ "$pid" != "0" ]]; then
      nsenter -t "$pid" -n tc qdisc show | grep -E "eth0|wg0" || echo "Belum ada aturan tc."
    fi
    echo ""

    echo -e "${BOLD}--- Cloudflare Trace Detail ---${NC}"
    curl -s --max-time 5 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace | grep -E "ip=|loc=|colo=|warp=|gateway=" || echo "Tidak dapat menjangkau endpoint trace."
  else
    echo -e "${RED}Container ${CONTAINER_NAME} belum terpasang.${NC}"
  fi
  pause
}

action_limits() {
  clear
  echo -e "${CYAN}${BOLD}=== ATUR LIMIT RAM, CPU & BANDWIDTH ===${NC}"
  if [[ ! -f "${WARP_DIR}/docker-compose.yml" ]]; then
    echo -e "${RED}MicroWARP belum terinstal.${NC}"
    pause
    return
  fi
  calc_25_resources
  echo "Rekomendasi 25% VPS ini: RAM=${RAM_LIMIT_MB}MB | CPU=${CPU_LIMIT} core | BW=125mbit"
  echo ""

  local in_ram="" in_cpu="" in_bw=""
  ask_tty "Masukkan Limit RAM dalam MB [${RAM_LIMIT_MB}]: " in_ram
  ask_tty "Masukkan Limit CPU dalam core [${CPU_LIMIT}]: " in_cpu
  ask_tty "Masukkan Limit Bandwidth [125mbit]: " in_bw

  in_ram="${in_ram:-$RAM_LIMIT_MB}"
  in_cpu="${in_cpu:-$CPU_LIMIT}"
  in_bw="${in_bw:-125mbit}"

  clear
  echo -e "${CYAN}${BOLD}=== MENERAPKAN LIMIT BARU ===${NC}"
  write_compose "$in_ram" "$in_cpu"
  cd "$WARP_DIR" && docker compose up -d
  sleep 3
  setup_bw_limiter "$in_bw"
  echo -e "${GREEN}[✓] Limit diperbarui: RAM=${in_ram}m, CPU=${in_cpu}, Bandwidth=${in_bw}.${NC}"
  pause
}

action_xray_routing() {
  if [[ ! -f "$XRAY_CFG" ]]; then
    clear
    echo -e "${RED}File $XRAY_CFG tidak ditemukan!${NC}"
    pause
    return
  fi

  mkdir -p "$WARP_DIR"
  touch "$CUSTOM_DOMAINS_FILE"

  while true; do
    clear
    local cur_mode mode_label ssh_st ssh_label
    cur_mode=$(get_xray_warp_mode)
    case "$cur_mode" in
      ALL)   mode_label="${GREEN}ALL-TRAFFIC WARP (Semua Trafik)${NC}" ;;
      SPLIT) mode_label="${CYAN}SPLIT-ROUTING WARP (Domain Pilihan)${NC}" ;;
      *)     mode_label="${RED}NONAKTIF (Direct)${NC}" ;;
    esac

    ssh_st=$(get_ssh_bridge_status)
    if [[ "$ssh_st" == "ON" ]]; then
      ssh_label="${GREEN}AKTIF (SSH-WS -> Xray Port ${SSH_BRIDGE_PORT} -> WARP/Direct)${NC}"
    else
      ssh_label="${RED}NONAKTIF (Direct VPS)${NC}"
    fi

    echo -e "${CYAN}${BOLD}=== INTEGRASI OUTBOUND & ROUTING XRAY ===${NC}"
    echo -e " Mode Xray WARP  : ${mode_label}"
    echo -e " Jalur SSH-WS    : ${ssh_label}"
    echo -e "${CYAN}--------------------------------------------------------${NC}"
    echo "  1) Aktifkan Split-Routing WARP (Default + Domain Custom)"
    echo "  2) Aktifkan All-Traffic WARP (Semua trafik keluar lewat WARP)"
    echo "  3) Input Domain Routing Custom (contoh.com -> *.contoh.com)"
    echo "  4) Cek Routing Aktif & Daftar Domain WARP"
    echo "  5) Hapus Domain Routing Tertentu"
    echo "  6) Hapus Split / All-Traffic (Nonaktifkan Outbound WARP)"
    echo -e "${CYAN}--------------------------------------------------------${NC}"
    echo "  7) Aktifkan SSH-WS -> Xray (Ikut Split/All-Traffic WARP)"
    echo "  8) Nonaktifkan SSH-WS -> Xray (Kembalikan ke Direct)"
    echo "  0) Kembali ke Menu Utama"
    echo -e "${CYAN}--------------------------------------------------------${NC}"

    local xopt=""
    ask_tty "Pilih opsi [0-8]: " xopt
    clear

    case "$xopt" in
      1)
        echo -e "${CYAN}${BOLD}=== AKTIFKAN SPLIT-ROUTING WARP ===${NC}"
        local bak="${XRAY_CFG}.bak.$(date +%s)"
        cp -pf "$XRAY_CFG" "$bak"
        ensure_warp_outbound_json "$XRAY_CFG" /tmp/xray_step1.json

        local custom_json="[]"
        if [[ -s "$CUSTOM_DOMAINS_FILE" ]]; then
          custom_json=$(jq -R -s 'split("\n") | map(select(length > 0))' "$CUSTOM_DOMAINS_FILE")
        fi

        jq --argjson custom "$custom_json" '
          .routing.domainStrategy = "AsIs" |
          .routing.rules = ([{
            "type": "field",
            "domain": ([
              "geosite:cloudflare",
              "geosite:netflix",
              "geosite:openai",
              "geosite:google",
              "domain:ipinfo.io",
              "domain:ifconfig.me"
            ] + $custom | unique),
            "outboundTag": "warp"
          }] + [.routing.rules[]? | select(.outboundTag != "warp")])
        ' /tmp/xray_step1.json > /tmp/xray_final.json
        rm -f /tmp/xray_step1.json

        if xray_validate_and_restart /tmp/xray_final.json "$bak"; then
          echo -e "${GREEN}[✓] Split-Routing WARP aktif (Outbound 127.0.0.1:${SOCKS_PORT})!${NC}"
        fi
        pause
        ;;

      2)
        echo -e "${CYAN}${BOLD}=== AKTIFKAN ALL-TRAFFIC WARP ===${NC}"
        local bak="${XRAY_CFG}.bak.$(date +%s)"
        cp -pf "$XRAY_CFG" "$bak"
        ensure_warp_outbound_json "$XRAY_CFG" /tmp/xray_step1.json

        jq '
          .routing.domainStrategy = "AsIs" |
          .routing.rules = (
            [.routing.rules[]? | select(.outboundTag != "warp" and .network != "tcp,udp")] +
            [{ "type": "field", "network": "tcp,udp", "outboundTag": "warp" }]
          )
        ' /tmp/xray_step1.json > /tmp/xray_final.json
        rm -f /tmp/xray_step1.json

        if xray_validate_and_restart /tmp/xray_final.json "$bak"; then
          echo -e "${GREEN}[✓] All-Traffic WARP aktif (Outbound 127.0.0.1:${SOCKS_PORT})!${NC}"
        fi
        pause
        ;;

      3)
        echo -e "${CYAN}${BOLD}=== INPUT DOMAIN ROUTING WARP ===${NC}"
        echo -e "Masukkan domain (contoh: ${BOLD}contoh.com${NC} atau pisah koma: ${BOLD}contoh.com, tiktok.com${NC})"
        echo -e "${YELLOW}Info: Format otomatis 'domain:contoh.com' mencakup contoh.com & semua *.contoh.com${NC}"
        echo ""
        local raw_input=""
        ask_tty "Domain: " raw_input

        if [[ -z "$raw_input" ]]; then
          echo -e "${RED}Input kosong, dibatalkan.${NC}"
          pause
          continue
        fi

        local added_list=()
        local item norm
        for item in ${raw_input//,/ }; do
          norm=$(normalize_xray_domain "$item" || true)
          if [[ -n "$norm" ]]; then
            added_list+=("$norm")
            grep -Fxq "$norm" "$CUSTOM_DOMAINS_FILE" 2>/dev/null || echo "$norm" >> "$CUSTOM_DOMAINS_FILE"
          fi
        done

        if [[ ${#added_list[@]} -eq 0 ]]; then
          echo -e "${RED}Tidak ada domain valid yang dimasukkan.${NC}"
          pause
          continue
        fi

        local add_json
        add_json=$(printf '%s\n' "${added_list[@]}" | jq -R -s 'split("\n") | map(select(length > 0))')

        local bak="${XRAY_CFG}.bak.$(date +%s)"
        cp -pf "$XRAY_CFG" "$bak"
        ensure_warp_outbound_json "$XRAY_CFG" /tmp/xray_step1.json

        jq --argjson add "$add_json" '
          .routing.domainStrategy = "AsIs" |
          (
            [.routing.rules[]? | select(.outboundTag == "warp" and (.domain != null)) | .domain[]] + $add | unique
          ) as $merged_domains |
          .routing.rules = ([{
            "type": "field",
            "domain": $merged_domains,
            "outboundTag": "warp"
          }] + [.routing.rules[]? | select(.outboundTag != "warp")])
        ' /tmp/xray_step1.json > /tmp/xray_final.json
        rm -f /tmp/xray_step1.json

        if xray_validate_and_restart /tmp/xray_final.json "$bak"; then
          echo -e "${GREEN}[✓] Domain berhasil ditambahkan ke Split-Routing WARP:${NC}"
          for d in "${added_list[@]}"; do
            local clean_d="${d#domain:}"
            echo -e "   • ${BOLD}${d}${NC} (mencakup ${clean_d} & *.${clean_d})"
          done
        fi
        pause
        ;;

      4)
        echo -e "${CYAN}${BOLD}=== CEK STATUS ROUTING XRAY WARP ===${NC}"
        echo -e "Mode Xray WARP : ${mode_label}"
        echo -e "Jalur SSH-WS   : ${ssh_label}"
        echo -e "Target SOCKS5  : 127.0.0.1:${SOCKS_PORT}"
        echo ""
        if [[ "$cur_mode" == "ALL" ]]; then
          echo -e "${GREEN}[✓] Seluruh trafik keluar Xray (network: tcp,udp) sedang diarahkan ke outbound 'warp' (127.0.0.1:${SOCKS_PORT}).${NC}"
        elif [[ "$cur_mode" == "SPLIT" ]]; then
          echo -e "${BOLD}Daftar Domain / Geosite Aktif Lewat WARP:${NC}"
          echo "--------------------------------------------------------"
          jq -r '.routing.rules[]? | select(.outboundTag == "warp" and (.domain != null)) | .domain[]' "$XRAY_CFG" | nl -w2 -s') '
          echo "--------------------------------------------------------"
          echo -e "${YELLOW}Catatan: Prefiks 'domain:namadomain.com' otomatis mencakup namadomain.com & *.namadomain.com${NC}"
        else
          echo -e "${YELLOW}Tidak ada rule routing WARP yang aktif di /etc/xray/config.json.${NC}"
        fi
        pause
        ;;

      5)
        echo -e "${CYAN}${BOLD}=== HAPUS DOMAIN ROUTING WARP ===${NC}"
        mapfile -t active_domains < <(jq -r '.routing.rules[]? | select(.outboundTag == "warp" and (.domain != null)) | .domain[]' "$XRAY_CFG" 2>/dev/null)

        if [[ ${#active_domains[@]} -eq 0 ]]; then
          echo -e "${YELLOW}Tidak ada daftar domain pada Split-Routing WARP saat ini.${NC}"
          pause
          continue
        fi

        local i=1
        for d in "${active_domains[@]}"; do
          printf "  %2d) %s\n" "$i" "$d"
          ((i++))
        done
        echo "   0) Batal"
        echo ""

        local del_idx=""
        ask_tty "Pilih nomor domain yang akan dihapus [1-${#active_domains[@]}]: " del_idx
        if [[ "$del_idx" == "0" || -z "$del_idx" ]]; then
          continue
        fi

        if ! [[ "$del_idx" =~ ^[0-9]+$ ]] || (( del_idx < 1 || del_idx > ${#active_domains[@]} )); then
          echo -e "${RED}Nomor tidak valid!${NC}"
          pause
          continue
        fi

        local target_domain="${active_domains[$((del_idx-1))]}"
        if [[ -f "$CUSTOM_DOMAINS_FILE" ]]; then
          grep -Fxv "$target_domain" "$CUSTOM_DOMAINS_FILE" > /tmp/cust_dom.tmp 2>/dev/null || true
          mv /tmp/cust_dom.tmp "$CUSTOM_DOMAINS_FILE"
        fi

        local bak="${XRAY_CFG}.bak.$(date +%s)"
        cp -pf "$XRAY_CFG" "$bak"

        jq --arg rem "$target_domain" '
          .routing.rules = (
            .routing.rules | map(
              if (.outboundTag == "warp" and (.domain != null)) then
                .domain = (.domain | map(select(. != $rem)))
              else
                .
              end
            ) | map(select((.outboundTag == "warp" and (.domain != null) and (.domain | length == 0)) | not))
          )
        ' "$XRAY_CFG" > /tmp/xray_del_dom.json

        if xray_validate_and_restart /tmp/xray_del_dom.json "$bak"; then
          echo -e "${GREEN}[✓] Domain '${target_domain}' berhasil dihapus dari routing WARP.${NC}"
        fi
        pause
        ;;

      6)
        echo -e "${CYAN}${BOLD}=== HAPUS SPLIT / ALL-TRAFFIC WARP ===${NC}"
        local bak="${XRAY_CFG}.bak.$(date +%s)"
        cp -pf "$XRAY_CFG" "$bak"
        jq '
          .outbounds = [.outbounds[]? | select(.tag != "warp")] |
          .routing.rules = [.routing.rules[]? | select(.outboundTag != "warp")]
        ' "$XRAY_CFG" > /tmp/xray_clean.json

        if xray_validate_and_restart /tmp/xray_clean.json "$bak"; then
          echo -e "${GREEN}[✓] Seluruh rule Split / All-Traffic & outbound WARP dihapus dari Xray.${NC}"
        fi
        pause
        ;;

      7)
        echo -e "${CYAN}${BOLD}=== AKTIFKAN JALUR SSH-WS -> XRAY ===${NC}"
        echo -e "${YELLOW}Info: Hanya trafik klien SSH VPN (UID 1000-60000) yang masuk ke Xray port ${SSH_BRIDGE_PORT}.${NC}"
        echo -e "${YELLOW}Akses root SSH port 22 (UID 0) tetap langsung & tidak terpengaruh.${NC}"
        echo ""

        local bak="${XRAY_CFG}.bak.$(date +%s)"
        cp -pf "$XRAY_CFG" "$bak"

        jq --arg tag "$SSH_BRIDGE_TAG" --argjson port "$SSH_BRIDGE_PORT" '
          .inbounds = ([.inbounds[]? | select(.tag != $tag and .port != $port)] + [{
            "tag": $tag,
            "port": $port,
            "listen": "127.0.0.1",
            "protocol": "dokodemo-door",
            "settings": {
              "network": "tcp",
              "followRedirect": true
            },
            "sniffing": {
              "enabled": true,
              "destOverride": ["http", "tls", "quic"],
              "routeOnly": false
            }
          }])
        ' "$XRAY_CFG" > /tmp/xray_ssh_bridge.json

        if xray_validate_and_restart /tmp/xray_ssh_bridge.json "$bak"; then
          apply_ssh_xray_iptables
          tee "$SSH_BRIDGE_SVC" >/dev/null <<SVC
[Unit]
Description=Redirect SSH-WS client traffic to Xray dokodemo-door
After=network-online.target firewalld.service ufw.service xray.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/menu-warp.sh --apply-ssh-fw
ExecStop=/usr/local/sbin/menu-warp.sh --remove-ssh-fw

[Install]
WantedBy=multi-user.target
SVC
          systemctl daemon-reload
          systemctl enable ssh-xray-bridge.service >/dev/null 2>&1 || true
          echo -e "${GREEN}[✓] Jalur SSH-WS -> Xray aktif! Klien SSH-WS kini mengikuti routing Xray (Split/All-Traffic WARP).${NC}"
        fi
        pause
        ;;

      8)
        echo -e "${CYAN}${BOLD}=== NONAKTIFKAN JALUR SSH-WS -> XRAY ===${NC}"
        remove_ssh_xray_iptables
        systemctl disable ssh-xray-bridge.service >/dev/null 2>&1 || true
        rm -f "$SSH_BRIDGE_SVC"
        systemctl daemon-reload

        local bak="${XRAY_CFG}.bak.$(date +%s)"
        cp -pf "$XRAY_CFG" "$bak"
        jq --arg tag "$SSH_BRIDGE_TAG" '
          .inbounds = [.inbounds[]? | select(.tag != $tag)]
        ' "$XRAY_CFG" > /tmp/xray_ssh_off.json

        if xray_validate_and_restart /tmp/xray_ssh_off.json "$bak"; then
          echo -e "${GREEN}[✓] Jalur SSH-WS -> Xray dimatikan. Trafik SSH-WS kembali Direct.${NC}"
        fi
        pause
        ;;

      0)
        clear
        return
        ;;

      *)
        echo -e "${RED}Pilihan tidak valid!${NC}"
        sleep 1
        ;;
    esac
  done
}

action_rotate_ip() {
  clear
  echo -e "${CYAN}${BOLD}=== GANTI / RESET AKUN & IP WARP ===${NC}"
  local confirm=""
  ask_tty "Hapus wg0.conf lama dan daftar ulang akun WARP baru? (y/n): " confirm
  clear
  if [[ "$confirm" =~ ^[Yy]$ ]]; then
    echo -e "${CYAN}${BOLD}=== REGISTRASI ULANG AKUN WARP ===${NC}"
    docker stop "$CONTAINER_NAME" 2>/dev/null || true
    rm -rf "${WARP_DIR}/data/"*
    cd "$WARP_DIR" && docker compose up -d
    sleep 6
    "$BW_SCRIPT" 2>/dev/null || true
    echo -e "${GREEN}[✓] Registrasi ulang selesai:${NC}"
    curl -s --max-time 6 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace | grep -E "warp=|ip=|colo=" || true
  fi
  pause
}

action_logs() {
  clear
  echo -e "${CYAN}${BOLD}=== LOG CONTAINER MICROWARP ===${NC}"
  docker logs --tail 35 "$CONTAINER_NAME" 2>&1 || echo "Container tidak ditemukan."
  pause
}

action_uninstall() {
  clear
  echo -e "${RED}${BOLD}=== UNINSTALL MICROWARP ===${NC}"
  local confirm=""
  ask_tty "Yakin ingin menghapus MicroWARP beserta seluruh datanya? (y/n): " confirm
  clear
  if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    return
  fi

  echo -e "${RED}${BOLD}=== MENGHAPUS MICROWARP ===${NC}"
  remove_ssh_xray_iptables
  systemctl disable ssh-xray-bridge.service >/dev/null 2>&1 || true
  rm -f "$SSH_BRIDGE_SVC"

  systemctl disable --now microwarp-bw-limit.timer 2>/dev/null || true
  rm -f /etc/systemd/system/microwarp-bw-limit.timer /etc/systemd/system/microwarp-bw-limit.service "$BW_SCRIPT"
  systemctl daemon-reload

  if [[ -f "${WARP_DIR}/docker-compose.yml" ]]; then
    cd "$WARP_DIR" && docker compose down --rmi all -v 2>/dev/null || true
  fi
  docker rm -f "$CONTAINER_NAME" 2>/dev/null || true
  rm -rf "$WARP_DIR"

  if [[ -f "$XRAY_CFG" ]]; then
    jq --arg tag "$SSH_BRIDGE_TAG" '
      .inbounds = [.inbounds[]? | select(.tag != $tag)] |
      .outbounds = [.outbounds[]? | select(.tag != "warp")] |
      .routing.rules = [.routing.rules[]? | select(.outboundTag != "warp")]
    ' "$XRAY_CFG" > /tmp/xray_uninst.json && mv /tmp/xray_uninst.json "$XRAY_CFG"
    xray run -test -config "$XRAY_CFG" >/dev/null 2>&1 && nohup bash -c 'sleep 2 && systemctl restart xray' >/dev/null 2>&1 &
    echo -e "${YELLOW}[*] Outbound WARP & inbound SSH-WS di Xray otomatis dibersihkan.${NC}"
  fi

  echo -e "${GREEN}[✓] MicroWARP berhasil di-uninstall sepenuhnya.${NC}"
  pause
}

# CLI hooks untuk systemd ssh-xray-bridge.service
if [[ "${1:-}" == "--apply-ssh-fw" ]]; then
  apply_ssh_xray_iptables
  exit 0
elif [[ "${1:-}" == "--remove-ssh-fw" ]]; then
  remove_ssh_xray_iptables
  exit 0
fi

check_root

while true; do
  clear
  echo -e "${CYAN}========================================================${NC}"
  echo -e "${BOLD}              MICROWARP MANAGER (SOCKS5)                ${NC}"
  echo -e "${CYAN}========================================================${NC}"
  echo -e " Status  : $(get_warp_status_badge)"
  echo -e " SSH-WS  : $(get_ssh_bridge_status) (via Xray Port ${SSH_BRIDGE_PORT})"
  echo -e " Listen  : 127.0.0.1:${SOCKS_PORT}"
  echo -e "${CYAN}--------------------------------------------------------${NC}"
  echo -e "  ${BOLD}[1]${NC} Install / Reinstall MicroWARP (Auto 25% Limit)"
  echo -e "  ${BOLD}[2]${NC} Start / Restart MicroWARP"
  echo -e "  ${BOLD}[3]${NC} Stop MicroWARP"
  echo -e "  ${BOLD}[4]${NC} Cek Status ON/OFF, Resource & Trace IP"
  echo -e "  ${BOLD}[5]${NC} Atur Limit RAM, CPU & Bandwidth"
  echo -e "  ${BOLD}[6]${NC} Integrasi Outbound & Routing Xray (+ SSH-WS Bridge)"
  echo -e "  ${BOLD}[7]${NC} Ganti / Reset IP WARP (Re-register)"
  echo -e "  ${BOLD}[8]${NC} Lihat Log Container"
  echo -e "  ${BOLD}[9]${NC} Uninstall MicroWARP"
  echo -e "  ${BOLD}[0]${NC} Keluar"
  echo -e "${CYAN}========================================================${NC}"

  choice=""
  ask_tty "Pilih menu [0-9]: " choice

  case "$choice" in
    1) clear; action_install ;;
    2) clear; action_restart ;;
    3) clear; action_stop ;;
    4) clear; action_status ;;
    5) clear; action_limits ;;
    6) clear; action_xray_routing ;;
    7) clear; action_rotate_ip ;;
    8) clear; action_logs ;;
    9) clear; action_uninstall ;;
    0) clear; break ;;
    *) clear; echo -e "${RED}Pilihan tidak valid: '${choice}'${NC}"; sleep 1 ;;
  esac
done
