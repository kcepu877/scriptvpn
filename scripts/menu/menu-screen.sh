#!/usr/bin/env bash

# ==============================================================================
# GNU Screen Session Manager (AlmaLinux / RHEL / Ubuntu / Debian)
# Path: /usr/local/sbin/menu-screen.sh
# ==============================================================================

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

get_screen_status() {
  if ! command -v screen >/dev/null 2>&1; then
    echo -e "${RED}BELUM TERINSTAL${NC}"
    return
  fi
  local count
  count=$(screen -ls 2>/dev/null | grep -cE '\((Detached|Attached)\)' || true)
  if [[ "$count" -gt 0 ]]; then
    echo -e "${GREEN}TERINSTAL (${count} Sesi Aktif)${NC}"
  else
    echo -e "${YELLOW}TERINSTAL (0 Sesi Aktif)${NC}"
  fi
}

parse_sessions() {
  SESSIONS=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && SESSIONS+=("$line")
  done < <(screen -ls 2>/dev/null | grep -E '\((Detached|Attached)\)' | sed -E 's/^[[:space:]]+//')
}

print_session_table() {
  parse_sessions
  if [[ ${#SESSIONS[@]} -eq 0 ]]; then
    echo -e "${YELLOW}Tidak ada sesi screen yang aktif saat ini.${NC}"
    return 1
  fi

  printf "${BOLD}%-4s %-28s %-24s %-12s${NC}\n" "No" "PID.Nama_Sesi" "Waktu Dibuat" "Status"
  echo "------------------------------------------------------------------------"
  local i=1
  for item in "${SESSIONS[@]}"; do
    local s_name s_time s_state
    s_name=$(echo "$item" | awk '{print $1}')
    s_time=$(echo "$item" | sed -E 's/^[^[:space:]]+[[:space:]]+\(([^)]+)\)[[:space:]]+\((Detached|Attached)\).*$/\1/')
    s_state=$(echo "$item" | grep -oE '\((Detached|Attached)\)' | tr -d '()')
    if [[ "$s_state" == "Attached" ]]; then
      printf "%-4s %-28s %-24s ${GREEN}%-12s${NC}\n" "[$i]" "$s_name" "$s_time" "$s_state"
    else
      printf "%-4s %-28s %-24s ${CYAN}%-12s${NC}\n" "[$i]" "$s_name" "$s_time" "$s_state"
    fi
    ((i++))
  done
  return 0
}

action_install() {
  clear
  echo -e "${CYAN}${BOLD}=== INSTALL GNU SCREEN ===${NC}"
  if command -v screen >/dev/null 2>&1; then
    echo -e "${GREEN}[✓] GNU Screen sudah terinstal:${NC} $(screen -v)"
    pause
    return
  fi

  echo -e "${YELLOW}[*] Mendeteksi OS dan menginstal paket screen...${NC}"
  if command -v dnf >/dev/null 2>&1; then
    dnf install -y epel-release 2>/dev/null || true
    dnf install -y screen
  elif command -v yum >/dev/null 2>&1; then
    yum install -y epel-release 2>/dev/null || true
    yum install -y screen
  elif command -v apt-get >/dev/null 2>&1; then
    apt-get update -y
    apt-get install -y screen
  else
    echo -e "${RED}[✗] Package manager tidak dikenali!${NC}"
    pause
    return
  fi

  if command -v screen >/dev/null 2>&1; then
    echo -e "${GREEN}[✓] Berhasil diinstal:${NC} $(screen -v)"
  else
    echo -e "${RED}[✗] Instalasi screen gagal. Periksa koneksi repo OS Anda.${NC}"
  fi
  pause
}

action_create() {
  clear
  echo -e "${CYAN}${BOLD}=== BUAT SESI SCREEN BARU ===${NC}"
  if ! command -v screen >/dev/null 2>&1; then
    echo -e "${RED}Screen belum terinstal. Pilih menu [1] terlebih dahulu.${NC}"
    pause
    return
  fi

  local s_name="" s_cmd="" s_mode=""
  ask_tty "Nama sesi baru (contoh: bot / xray / backup): " s_name
  if [[ -z "$s_name" ]]; then
    echo -e "${RED}Nama sesi tidak boleh kosong!${NC}"
    pause
    return
  fi

  # Bersihkan spasi/karakter aneh pada nama sesi
  s_name=$(printf '%s' "$s_name" | tr -cd 'a-zA-Z0-9._-')

  ask_tty "Perintah yang dijalankan di sesi (kosongkan untuk shell biasa): " s_cmd
  echo ""
  echo "Mode setelah dibuat:"
  echo "  1) Jalan di background (Detached)"
  echo "  2) Langsung masuk ke sesi (Attached - keluar pakai Ctrl+A lalu D)"
  ask_tty "Pilih mode [1/2, default 1]: " s_mode
  s_mode="${s_mode:-1}"

  clear
  if [[ "$s_mode" == "2" ]]; then
    echo -e "${GREEN}[*] Masuk ke sesi '${s_name}'... (Tekan Ctrl+A lalu D untuk detach)${NC}"
    sleep 1
    if [[ -n "$s_cmd" ]]; then
      screen -S "$s_name" bash -lc "$s_cmd; exec bash" </dev/tty >/dev/tty 2>&1
    else
      screen -S "$s_name" </dev/tty >/dev/tty 2>&1
    fi
    clear
    echo -e "${YELLOW}[!] Anda keluar/detach dari sesi '${s_name}'.${NC}"
  else
    if [[ -n "$s_cmd" ]]; then
      screen -dmS "$s_name" bash -lc "$s_cmd; exec bash"
    else
      screen -dmS "$s_name"
    fi
    echo -e "${GREEN}[✓] Sesi '${s_name}' berhasil dibuat di background (Detached).${NC}"
  fi
  pause
}

action_attach() {
  clear
  echo -e "${CYAN}${BOLD}=== MASUK KE SESI SCREEN AKTIF ===${NC}"
  if ! command -v screen >/dev/null 2>&1; then
    echo -e "${RED}Screen belum terinstal.${NC}"
    pause
    return
  fi

  if ! print_session_table; then
    pause
    return
  fi

  echo ""
  echo -e "${YELLOW}Info: Setelah masuk, tekan Ctrl+A lalu D untuk keluar tanpa mematikan sesi.${NC}"
  local pick=""
  ask_tty "Pilih nomor sesi [1-${#SESSIONS[@]}] (0 untuk batal): " pick

  if [[ "$pick" == "0" || -z "$pick" ]]; then
    clear
    return
  fi

  if ! [[ "$pick" =~ ^[0-9]+$ ]] || (( pick < 1 || pick > ${#SESSIONS[@]} )); then
    echo -e "${RED}Nomor sesi tidak valid!${NC}"
    pause
    return
  fi

  local target
  target=$(echo "${SESSIONS[$((pick-1))]}" | awk '{print $1}')
  clear
  echo -e "${GREEN}[*] Menghubungkan ke sesi ${target}...${NC}"
  sleep 1
  # -x mendukung multi-attach baik sesi Detached maupun Attached
  screen -x "$target" </dev/tty >/dev/tty 2>&1 || screen -r "$target" </dev/tty >/dev/tty 2>&1
  clear
  echo -e "${YELLOW}[!] Kembali dari sesi ${target}.${NC}"
  pause
}

action_delete() {
  clear
  echo -e "${CYAN}${BOLD}=== HAPUS SESI SCREEN ===${NC}"
  if ! command -v screen >/dev/null 2>&1; then
    echo -e "${RED}Screen belum terinstal.${NC}"
    pause
    return
  fi

  screen -wipe >/dev/null 2>&1 || true

  if ! print_session_table; then
    pause
    return
  fi

  echo ""
  echo -e "  ${BOLD}[A]${NC} Hapus SEMUA sesi aktif"
  echo -e "  ${BOLD}[0]${NC} Batal"
  echo ""

  local pick=""
  ask_tty "Pilih nomor sesi [1-${#SESSIONS[@]}] atau [A]: " pick

  clear
  if [[ "$pick" == "0" || -z "$pick" ]]; then
    return
  elif [[ "$pick" =~ ^[Aa]$ ]]; then
    for item in "${SESSIONS[@]}"; do
      local t
      t=$(echo "$item" | awk '{print $1}')
      screen -S "$t" -X quit 2>/dev/null || true
    done
    screen -wipe >/dev/null 2>&1 || true
    echo -e "${GREEN}[✓] Semua sesi screen berhasil dihapus.${NC}"
  elif [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#SESSIONS[@]} )); then
    local target
    target=$(echo "${SESSIONS[$((pick-1))]}" | awk '{print $1}')
    screen -S "$target" -X quit 2>/dev/null || true
    screen -wipe >/dev/null 2>&1 || true
    echo -e "${GREEN}[✓] Sesi '${target}' berhasil dihapus.${NC}"
  else
    echo -e "${RED}Pilihan tidak valid!${NC}"
  fi
  pause
}

action_status() {
  clear
  echo -e "${CYAN}${BOLD}=== CEK STATUS & DAFTAR SESI SCREEN ===${NC}"
  if ! command -v screen >/dev/null 2>&1; then
    echo -e "${RED}Status: Screen belum terinstal.${NC}"
    pause
    return
  fi

  screen -wipe >/dev/null 2>&1 || true
  echo -e "Versi  : $(screen -v)"
  echo -e "Status : $(get_screen_status)"
  echo ""
  print_session_table || true
  pause
}

check_root

while true; do
  clear
  echo -e "${CYAN}========================================================${NC}"
  echo -e "${BOLD}                  GNU SCREEN MANAGER                    ${NC}"
  echo -e "${CYAN}========================================================${NC}"
  echo -e " Status  : $(get_screen_status)"
  echo -e "${CYAN}--------------------------------------------------------${NC}"
  echo -e "  ${BOLD}[1]${NC} Install GNU Screen (AlmaLinux / Ubuntu / Debian)"
  echo -e "  ${BOLD}[2]${NC} Buat Sesi Screen Baru"
  echo -e "  ${BOLD}[3]${NC} Masuk ke Sesi Aktif (Attach / Resume)"
  echo -e "  ${BOLD}[4]${NC} Hapus Sesi Screen (Satuan / Semua)"
  echo -e "  ${BOLD}[5]${NC} Cek Status & Daftar Sesi Aktif"
  echo -e "  ${BOLD}[0]${NC} Keluar"
  echo -e "${CYAN}========================================================${NC}"

  choice=""
  ask_tty "Pilih menu [0-5]: " choice

  case "$choice" in
    1) clear; action_install ;;
    2) clear; action_create ;;
    3) clear; action_attach ;;
    4) clear; action_delete ;;
    5) clear; action_status ;;
    0) clear; break ;;
    *) clear; echo -e "${RED}Pilihan tidak valid: '${choice}'${NC}"; sleep 1 ;;
  esac
done
