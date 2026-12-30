#!/usr/bin/env bash

# ==============================================================================
# Auto Resource Guard & Session Limiter (Max 25% Lock + Auto Kill/Restart >30%)
# Path: /usr/local/sbin/menu-beban.sh
# Kompatibel: AlmaLinux / RHEL / Ubuntu / Debian
# ==============================================================================

CONF_FILE="/etc/menu-beban.conf"
LOG_FILE="/var/log/menu-beban.log"
STATE_DIR="/run/menu-beban"
SERVICE_FILE="/etc/systemd/system/menu-beban-guard.service"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

mkdir -p "$STATE_DIR"

# Buat konfigurasi default jika belum ada
init_config() {
  if [[ ! -f "$CONF_FILE" ]]; then
    cat <<'CFG' > "$CONF_FILE"
TRIGGER_PCT=30
LOCK_MAX_PCT=25
CHECK_INTERVAL=5
STRIKE_LIMIT=2
ACTION_MODE="kill_restart"
AUTO_LIMIT_SCREEN=1
WHITELIST_REGEX="^(systemd|init|kthreadd|rcu_|migration|ksoftirqd|watchdog|sshd|agetty|dbus-daemon|systemd-journald|systemd-logind|systemd-udevd|dockerd|containerd|menu-beban)"
CFG
  fi
  source "$CONF_FILE"
}

init_config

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

calc_25_bounds() {
  TOTAL_RAM_MB=$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)
  MAX_RAM_MB=$(( TOTAL_RAM_MB * LOCK_MAX_PCT / 100 ))
  [[ "$MAX_RAM_MB" -lt 64 ]] && MAX_RAM_MB=64
  MAX_RAM_BYTES=$(( MAX_RAM_MB * 1024 * 1024 ))

  TOTAL_CPU=$(nproc 2>/dev/null || echo 1)
  # CPUQuota systemd dihitung per 100% = 1 core, jadi 25% total kapasitas = TOTAL_CPU * 25%
  QUOTA_TOTAL_PCT=$(( TOTAL_CPU * LOCK_MAX_PCT ))
}

log_msg() {
  local msg="$1"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $msg" >> "$LOG_FILE"
}

# Kunci PID ke cgroup maksimal 25% CPU & RAM (mendukung cgroup v2 & v1)
enforce_cgroup_25() {
  local pid="$1"
  [[ ! -d "/proc/$pid" ]] && return 0
  calc_25_bounds

  # Deteksi cgroup v2
  if [[ -f /sys/fs/cgroup/cgroup.controllers ]]; then
    local cg_dir="/sys/fs/cgroup/menu_beban_limit_${pid}"
    mkdir -p "$cg_dir" 2>/dev/null || return 0
    # Period 100000us (100ms), quota = (TOTAL_CPU * LOCK_MAX_PCT / 100) * 100000
    local quota_us=$(( TOTAL_CPU * LOCK_MAX_PCT * 1000 ))
    echo "${quota_us} 100000" > "${cg_dir}/cpu.max" 2>/dev/null || true
    echo "${MAX_RAM_BYTES}" > "${cg_dir}/memory.max" 2>/dev/null || true
    echo "$pid" > "${cg_dir}/cgroup.procs" 2>/dev/null || true
  elif [[ -d /sys/fs/cgroup/cpu ]] && [[ -d /sys/fs/cgroup/memory ]]; then
    # Fallback cgroup v1 (AlmaLinux 8 / Debian 10)
    local cg_cpu="/sys/fs/cgroup/cpu/menu_beban_${pid}"
    local cg_mem="/sys/fs/cgroup/memory/menu_beban_${pid}"
    mkdir -p "$cg_cpu" "$cg_mem" 2>/dev/null || true
    local quota_us=$(( TOTAL_CPU * LOCK_MAX_PCT * 1000 ))
    echo "100000" > "${cg_cpu}/cpu.cfs_period_us" 2>/dev/null || true
    echo "${quota_us}" > "${cg_cpu}/cpu.cfs_quota_us" 2>/dev/null || true
    echo "${MAX_RAM_BYTES}" > "${cg_mem}/memory.limit_in_bytes" 2>/dev/null || true
    echo "$pid" > "${cg_cpu}/tasks" 2>/dev/null || true
    echo "$pid" > "${cg_mem}/tasks" 2>/dev/null || true
  fi
}

# Otomatis kunci semua sesi screen aktif agar max 25% CPU & RAM
lock_all_screen_sessions() {
  command -v screen >/dev/null 2>&1 || return 0
  local spid
  while IFS= read -r spid; do
    [[ -z "$spid" ]] && continue
    enforce_cgroup_25 "$spid"
    # Kunci juga seluruh child process di dalam sesi screen tersebut
    for cpid in $(pgrep -P "$spid" 2>/dev/null || true); do
      enforce_cgroup_25 "$cpid"
    done
  done < <(pgrep -x screen 2>/dev/null || true)
}

# Cek apakah PID milik sesi screen (mengembalikan nama sesi screen jika ya)
find_parent_screen() {
  local cur="$1"
  local depth=0
  while [[ "$cur" -gt 1 && "$depth" -lt 10 ]]; do
    local comm
    comm=$(ps -p "$cur" -o comm= 2>/dev/null | tr -d ' ')
    if [[ "$comm" == "screen" ]]; then
      screen -ls 2>/dev/null | awk -v p="^${cur}\\." '$1 ~ p {print $1; exit}'
      return 0
    fi
    cur=$(ps -p "$cur" -o ppid= 2>/dev/null | tr -d ' ')
    [[ -z "$cur" ]] && break
    ((depth++))
  done
  return 1
}

# Cek apakah PID milik unit systemd service
find_systemd_unit() {
  local pid="$1"
  local unit
  unit=$(awk -F/ '/name=systemd|0::/ {for(i=1;i<=NF;i++) if($i ~ /\.service$/) print $i}' "/proc/${pid}/cgroup" 2>/dev/null | head -n1)
  [[ -n "$unit" ]] && echo "$unit"
}

# Eksekusi tindakan terhadap proses yang melewati TRIGGER_PCT (>30%)
handle_overlimit_process() {
  local pid="$1"
  local comm="$2"
  local cpu="$3"
  local mem="$4"
  local full_cmd="$5"

  # 1. Selalu kunci cgroup ke max 25% terlebih dahulu
  enforce_cgroup_25 "$pid"

  if [[ "$ACTION_MODE" == "throttle_only" ]]; then
    log_msg "THROTTLE (${LOCK_MAX_PCT}%): PID=${pid} (${comm}) CPU=${cpu}% RAM=${mem}%"
    return 0
  fi

  # 2. Cek apakah milik systemd service
  local svc_unit
  svc_unit=$(find_systemd_unit "$pid" || true)
  if [[ -n "$svc_unit" && "$svc_unit" != "user@0.service" && "$svc_unit" != "ssh.service" && "$svc_unit" != "sshd.service" ]]; then
    log_msg "RELOAD/RESTART SERVICE: ${svc_unit} (PID=${pid}, CPU=${cpu}%, RAM=${mem}%) -> Lock ${LOCK_MAX_PCT}%"
    systemctl reload-or-restart "$svc_unit" 2>/dev/null || systemctl restart "$svc_unit" 2>/dev/null || true
    sleep 2
    local new_pid
    new_pid=$(systemctl show -p MainPID --value "$svc_unit" 2>/dev/null || echo 0)
    [[ "$new_pid" -gt 1 ]] && enforce_cgroup_25 "$new_pid"
    return 0
  fi

  # 3. Cek apakah berjalan di dalam sesi screen
  local scr_session
  scr_session=$(find_parent_screen "$pid" || true)
  if [[ -n "$scr_session" ]]; then
    local scr_short="${scr_session#*.}"
    log_msg "KILL & RESTART SCREEN: Sesi=${scr_session} (PID=${pid}, CPU=${cpu}%, RAM=${mem}%) CMD='${full_cmd}'"
    kill -15 "$pid" 2>/dev/null || true
    sleep 1
    kill -9 "$pid" 2>/dev/null || true
    screen -S "$scr_session" -X quit 2>/dev/null || true
    screen -wipe >/dev/null 2>&1 || true

    # Jalankan ulang sesi screen dengan batas maksimal 25%
    if [[ -n "$full_cmd" && "$full_cmd" != "-bash" && "$full_cmd" != "bash" ]]; then
      screen -dmS "$scr_short" bash -lc "$full_cmd; exec bash"
    else
      screen -dmS "$scr_short"
    fi
    sleep 1
    lock_all_screen_sessions
    return 0
  fi

  # 4. Proses standalone biasa -> Kill
  log_msg "KILL PROCESS: PID=${pid} (${comm}) CPU=${cpu}% RAM=${mem}% CMD='${full_cmd}'"
  kill -15 "$pid" 2>/dev/null || true
  sleep 1
  [[ -d "/proc/$pid" ]] && kill -9 "$pid" 2>/dev/null || true
}

# Satu siklus pemindaian daemon
run_guard_cycle() {
  init_config
  # Kunci diri sendiri (menu-beban) maksimal 25%
  enforce_cgroup_25 "$$"

  # Kunci semua sesi screen yang aktif ke max 25%
  if [[ "$AUTO_LIMIT_SCREEN" -eq 1 ]]; then
    lock_all_screen_sessions
  fi

  local active_pids=()
  while IFS=$'\t' read -r pid user cpu mem comm args; do
    [[ -z "$pid" || "$pid" == "$$" ]] && continue
    [[ "$comm" =~ $WHITELIST_REGEX ]] && continue

    active_pids+=("$pid")
    local strike_file="${STATE_DIR}/strike_${pid}"
    local strikes=0
    [[ -f "$strike_file" ]] && strikes=$(cat "$strike_file" 2>/dev/null || echo 0)
    ((strikes++))
    echo "$strikes" > "$strike_file"

    if (( strikes >= STRIKE_LIMIT )); then
      rm -f "$strike_file"
      handle_overlimit_process "$pid" "$comm" "$cpu" "$mem" "$args"
    else
      # Pada pelanggaran pertama, langsung kunci cgroup 25% sambil menunggu konfirmasi strike ke-2
      enforce_cgroup_25 "$pid"
    fi
  done < <(ps -eo pid=,user=,%cpu=,%mem=,comm=,args= --sort=-%cpu | awk -v th="$TRIGGER_PCT" '
    {
      cpu = $3 + 0
      mem = $4 + 0
      if (cpu > th || mem > th) {
        cmd = ""
        for (i = 6; i <= NF; i++) cmd = cmd (i == 6 ? "" : " ") $i
        printf "%s\t%s\t%.1f\t%.1f\t%s\t%s\n", $1, $2, cpu, mem, $5, cmd
      }
    }
  ')

  # Bersihkan file strike untuk PID yang sudah turun di bawah 30%
  for sf in "${STATE_DIR}"/strike_*; do
    [[ ! -e "$sf" ]] && continue
    local sp="${sf##*strike_}"
    local still_high=0
    for ap in "${active_pids[@]}"; do
      [[ "$ap" == "$sp" ]] && still_high=1 && break
    done
    [[ "$still_high" -eq 0 ]] && rm -f "$sf"
  done
}

install_guard_service() {
  calc_25_bounds
  cat <<UNIT > "$SERVICE_FILE"
[Unit]
Description=Menu-Beban Auto Guard (Lock 25% & Auto Kill/Restart >30%)
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/menu-beban.sh --daemon
Restart=always
RestartSec=3
CPUQuota=${QUOTA_TOTAL_PCT}%
MemoryMax=${MAX_RAM_MB}M
MemoryLimit=${MAX_RAM_MB}M
Nice=10

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable --now menu-beban-guard.service
}

get_guard_badge() {
  if systemctl is-active --quiet menu-beban-guard.service 2>/dev/null; then
    echo -e "${GREEN}AKTIF (Trigger >${TRIGGER_PCT}% | Lock Max ${LOCK_MAX_PCT}%)${NC}"
  else
    echo -e "${RED}NONAKTIF${NC}"
  fi
}

show_snapshot() {
  init_config
  calc_25_bounds
  local now host used_mem mem_pct load_avg
  now=$(date '+%Y-%m-%d %H:%M:%S')
  host=$(hostname)
  used_mem=$(free -m | awk '/^Mem:/ {print $3}')
  mem_pct=$(awk -v u="$used_mem" -v t="$TOTAL_RAM_MB" 'BEGIN {printf "%.1f", (u/t)*100}')
  load_avg=$(awk '{print $1", "$2", "$3}' /proc/loadavg)

  echo -e "${CYAN}================================================================================${NC}"
  echo -e "${BOLD} MONITOR PROSES > ${TRIGGER_PCT}% & AUTO-LOCK ${LOCK_MAX_PCT}% | ${host} (${now})${NC}"
  echo -e "${CYAN}================================================================================${NC}"
  echo -e " RAM Terpakai : ${BOLD}${used_mem}/${TOTAL_RAM_MB} MB (${mem_pct}%)${NC} | Max Lock: ${BOLD}${MAX_RAM_MB} MB (${LOCK_MAX_PCT}%)${NC}"
  echo -e " Total CPU    : ${BOLD}${TOTAL_CPU} Core${NC} | Max Quota: ${BOLD}${QUOTA_TOTAL_PCT}% (${LOCK_MAX_PCT}% total)${NC} | Load: ${load_avg}"
  echo -e " Guard Status : $(get_guard_badge) | Mode: ${BOLD}${ACTION_MODE}${NC}"
  echo -e "${CYAN}--------------------------------------------------------------------------------${NC}"

  local high_procs
  high_procs=$(ps -eo pid,user,%cpu,%mem,rss,comm,args --sort=-%cpu | awk -v th="$TRIGGER_PCT" '
    NR > 1 {
      cpu = $3 + 0
      mem = $4 + 0
      if (cpu > th || mem > th) {
        rss_mb = sprintf("%.1f MB", $5 / 1024)
        cmd = ""
        for (i = 7; i <= NF; i++) cmd = cmd (i == 7 ? "" : " ") $i
        if (length(cmd) > 48) cmd = substr(cmd, 1, 45) "..."
        printf "%-7s %-10s %6.1f%%  %6.1f%%  %-10s %s\n", $1, $2, cpu, mem, rss_mb, cmd
      }
    }
  ')

  if [[ -z "$high_procs" ]]; then
    echo -e " ${GREEN}[✓] AMAN — Tidak ada proses yang melewati ${TRIGGER_PCT}% CPU/RAM.${NC}"
  else
    echo -e " ${RED}${BOLD}[!] PROSES DI ATAS ${TRIGGER_PCT}%:${NC}"
    printf " ${BOLD}%-7s %-10s %7s  %7s  %-10s %s${NC}\n" "PID" "USER" "CPU%" "RAM%" "RSS" "COMMAND"
    echo " ------------------------------------------------------------------------------"
    while IFS= read -r line; do
      echo -e " ${YELLOW}${line}${NC}"
    done <<< "$high_procs"
  fi
  echo -e "${CYAN}================================================================================${NC}"
}

action_toggle_guard() {
  clear
  echo -e "${CYAN}${BOLD}=== AKTIFKAN / NONAKTIFKAN AUTO GUARD ===${NC}"
  if systemctl is-active --quiet menu-beban-guard.service 2>/dev/null; then
    systemctl disable --now menu-beban-guard.service
    echo -e "${YELLOW}[!] Auto Guard dihentikan.${NC}"
  else
    install_guard_service
    echo -e "${GREEN}[✓] Auto Guard aktif & terkunci maksimal ${LOCK_MAX_PCT}% CPU/RAM!${NC}"
  fi
  pause
}

action_mode_select() {
  clear
  echo -e "${CYAN}${BOLD}=== PILIH MODE TINDAKAN SAAT PROSES > ${TRIGGER_PCT}% ===${NC}"
  echo "1) Auto Kill & Restart/Reload + Lock Max ${LOCK_MAX_PCT}% (Rekomendasi)"
  echo "2) Throttle / Kunci ke Max ${LOCK_MAX_PCT}% saja (Tanpa Kill)"
  echo "0) Batal"
  echo ""
  local m=""
  ask_tty "Pilih mode [0-2]: " m
  case "$m" in
    1)
      sed -i 's/^ACTION_MODE=.*/ACTION_MODE="kill_restart"/' "$CONF_FILE"
      systemctl restart menu-beban-guard.service 2>/dev/null || true
      echo -e "${GREEN}[✓] Mode diubah ke: Auto Kill & Restart/Reload + Lock ${LOCK_MAX_PCT}%.${NC}"
      ;;
    2)
      sed -i 's/^ACTION_MODE=.*/ACTION_MODE="throttle_only"/' "$CONF_FILE"
      systemctl restart menu-beban-guard.service 2>/dev/null || true
      echo -e "${GREEN}[✓] Mode diubah ke: Throttle Max ${LOCK_MAX_PCT}% tanpa kill.${NC}"
      ;;
  esac
  pause
}

action_lock_screens_now() {
  clear
  echo -e "${CYAN}${BOLD}=== KUNCI SEMUA SESI SCREEN KE MAX ${LOCK_MAX_PCT}% ===${NC}"
  lock_all_screen_sessions
  calc_25_bounds
  local count
  count=$(pgrep -x screen 2>/dev/null | wc -l || echo 0)
  echo -e "${GREEN}[✓] ${count} sesi screen aktif telah dikunci maksimal ${LOCK_MAX_PCT}% CPU & ${MAX_RAM_MB} MB RAM.${NC}"
  pause
}

action_clean_now() {
  clear
  echo -e "${CYAN}${BOLD}=== EKSEKUSI PEMBERSIHAN PROSES > ${TRIGGER_PCT}% SEKARANG ===${NC}"
  STRIKE_LIMIT=1
  run_guard_cycle
  echo -e "${GREEN}[✓] Pemindaian & penindakan selesai. Cek log untuk detail aksi.${NC}"
  pause
}

action_logs() {
  clear
  echo -e "${CYAN}${BOLD}=== RIWAYAT LOG AUTO GUARD (/var/log/menu-beban.log) ===${NC}"
  if [[ -f "$LOG_FILE" ]]; then
    tail -n 30 "$LOG_FILE"
  else
    echo "Belum ada catatan pelanggaran > ${TRIGGER_PCT}%."
  fi
  pause
}

# ==============================================================================
# ENTRYPOINT (CLI FLAGS vs INTERACTIVE MENU)
# ==============================================================================
if [[ "${1:-}" == "--daemon" ]]; then
  enforce_cgroup_25 "$$"
  while true; do
    run_guard_cycle
    sleep "${CHECK_INTERVAL:-5}"
  done
  exit 0
elif [[ "${1:-}" == "--watch" || "${1:-}" == "-w" ]]; then
  enforce_cgroup_25 "$$"
  while true; do
    clear
    show_snapshot
    echo -e " ${CYAN}Live Monitor (refresh 3 detik)... Tekan [Ctrl+C] untuk keluar.${NC}"
    sleep 3
  done
  exit 0
elif [[ -n "${1:-}" ]]; then
  [[ "${1}" =~ ^[0-9]+$ ]] && TRIGGER_PCT="${1}"
  enforce_cgroup_25 "$$"
  show_snapshot
  exit 0
fi

check_root
# Pastikan proses menu interaktif ini juga terkunci max 25%
enforce_cgroup_25 "$$"

while true; do
  init_config
  clear
  show_snapshot
  echo -e "  ${BOLD}[1]${NC} Aktifkan / Matikan Auto Guard (Background Service)"
  echo -e "  ${BOLD}[2]${NC} Pilih Mode: Auto Kill & Restart vs Throttle 25%"
  echo -e "  ${BOLD}[3]${NC} Kunci Semua Sesi Screen Aktif ke Max 25% Sekarang"
  echo -e "  ${BOLD}[4]${NC} Jalankan Kill & Restart Proses >30% Sekarang"
  echo -e "  ${BOLD}[5]${NC} Pantau Live Real-Time (--watch)"
  echo -e "  ${BOLD}[6]${NC} Lihat Log Aksi Kill / Restart / Lock"
  echo -e "  ${BOLD}[0]${NC} Keluar"
  echo -e "${CYAN}================================================================================${NC}"

  choice=""
  ask_tty "Pilih menu [0-6]: " choice

  case "$choice" in
    1) clear; action_toggle_guard ;;
    2) clear; action_mode_select ;;
    3) clear; action_lock_screens_now ;;
    4) clear; action_clean_now ;;
    5) clear; exec /usr/local/sbin/menu-beban.sh --watch ;;
    6) clear; action_logs ;;
    0) clear; break ;;
    *) clear; echo -e "${RED}Pilihan tidak valid: '${choice}'${NC}"; sleep 1 ;;
  esac
done
