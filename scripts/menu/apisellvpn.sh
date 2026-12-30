#!/bin/bash
clear
# === Warna ===
green="\e[38;5;82m"
red="\e[38;5;196m"
neutral="\e[0m"
orange="\e[38;5;130m"
blue="\e[38;5;39m"
yellow="\e[38;5;226m"
purple="\e[38;5;141m"
bold_white="\e[1;37m"
pink="\e[38;5;205m"
reset="\e[0m"

PKG_MANAGER=""

detect_pkg_manager() {
    if command -v dnf >/dev/null 2>&1; then
        PKG_MANAGER="dnf"
    elif command -v apt-get >/dev/null 2>&1; then
        PKG_MANAGER="apt"
        export DEBIAN_FRONTEND=noninteractive
    else
        echo -e "${red}❌ FATAL: Package manager (dnf/apt) tidak ditemukan!${neutral}"
        exit 1
    fi
    echo -e "${blue}📦 Package manager terdeteksi: ${bold_white}${PKG_MANAGER}${neutral}"
}

install_packages() {
    local pkgs=("$@")
    if [ "$PKG_MANAGER" = "dnf" ]; then
        dnf install -y "${pkgs[@]}" 2>/dev/null
    elif [ "$PKG_MANAGER" = "apt" ]; then
        apt-get update -qq && apt-get install -y -qq "${pkgs[@]}" 2>/dev/null
    fi
}

install_node22_system() {
    if [ "$PKG_MANAGER" = "dnf" ]; then
        dnf install -y epel-release
        curl -fsSL https://rpm.nodesource.com/setup_22.x | bash -
        dnf install -y nodejs
    elif [ "$PKG_MANAGER" = "apt" ]; then
        apt-get update -qq && apt-get install -y -qq ca-certificates curl gnupg
        curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
        apt-get install -y -qq nodejs
    fi
}

open_firewall_port() {
    local port="$1"
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --permanent --add-port="${port}/tcp" 2>/dev/null
        firewall-cmd --reload 2>/dev/null
    elif command -v ufw >/dev/null 2>&1; then
        if ufw status 2>/dev/null | grep -qi "active"; then
            ufw allow "${port}/tcp" >/dev/null 2>&1
        fi
    fi
}

print_header() {
    echo -e "${green}⛓️  SCURITY-NETWORK v12.0.3 :: [Ω-Protocol]${neutral}"
    echo -e "${blue}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${neutral}"
    echo -e "   ⚙️  ${bold_white}Secure${neutral} | ${green}Fast${neutral} | ${purple}Adaptive${neutral} | ${yellow}Next-Gen${neutral}"
    echo -e "${blue}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${neutral}\n"
}

print_rainbow() {
    local text="$1"
    local length=${#text}
    local start_color=(0 5 0)
    local mid_color=(0 200 0)
    local end_color=(0 5 0)
    for ((i = 0; i < length; i++)); do
        local progress=$(echo "scale=2; $i / ($length - 1)" | bc)
        if (($(echo "$progress < 0.5" | bc -l))); then
            local factor=$(echo "scale=2; $progress * 2" | bc)
            r=$(echo "scale=0; (${start_color[0]} * (1-$factor) + ${mid_color[0]} * $factor)/1" | bc)
            g=$(echo "scale=0; (${start_color[1]} * (1-$factor) + ${mid_color[1]} * $factor)/1" | bc)
            b=$(echo "scale=0; (${start_color[2]} * (1-$factor) + ${mid_color[2]} * $factor)/1" | bc)
        else
            local factor=$(echo "scale=2; ($progress - 0.5) * 2" | bc)
            r=$(echo "scale=0; (${mid_color[0]} * (1-$factor) + ${end_color[0]} * $factor)/1" | bc)
            g=$(echo "scale=0; (${mid_color[1]} * (1-$factor) + ${end_color[1]} * $factor)/1" | bc)
            b=$(echo "scale=0; (${mid_color[2]} * (1-$factor) + ${end_color[2]} * $factor)/1" | bc)
        fi
        printf "\e[38;2;%d;%d;%dm%s" "$r" "$g" "$b" "${text:$i:1}"
    done
    echo -e "$reset"
}

cek_status() {
    if systemctl is-active --quiet "$1"; then
        echo -e "${green}🟢 ONLINE${neutral}"
    else
        echo -e "${red}🔴 OFFLINE${neutral}"
    fi
}

# === FIX NVM: PAKSA NODE SISTEM, JANGAN NVM ===
get_system_node() {
    # Prioritas: /usr/bin/node -> /usr/local/bin/node -> baru which node (tapi tolak NVM)
    if [ -x /usr/bin/node ]; then
        echo "/usr/bin/node"
        return 0
    fi
    if [ -x /usr/local/bin/node ]; then
        echo "/usr/local/bin/node"
        return 0
    fi
    local W=$(which node 2>/dev/null)
    if [[ -n "$W" && "$W" != *".nvm"* && -x "$W" ]]; then
        echo "$W"
        return 0
    fi
    echo ""
}

setup_bot() {
    print_header
    detect_pkg_manager
    print_rainbow "🚀 Initializing APISELLVPN Setup..."
    mkdir -p /usr/local/sbin/api-sellvpn
    mkdir -p /etc/api
    cd /usr/local/sbin/api-sellvpn || exit 1
    echo -e "${blue}📁 Lokasi install: $(pwd)${neutral}"

    install_packages bc lsof curl

    # === CEK NODE SISTEM, BUKAN NVM ===
    NODE_BIN=$(get_system_node)
    NODE_VERSION=$(echo "$NODE_BIN" | xargs -r -I{} sh -c '{} -v 2>/dev/null | grep -oP "(?<=v)\\d+"' || echo "0")

    # Kalo NODE_BIN kosong / versi < 22, install ulang Node sistem
    if [ -z "$NODE_BIN" ] || [ "${NODE_VERSION:-0}" -lt 22 ]; then
        echo -e "${yellow}📦 Installing Node.js v22 (${PKG_MANAGER} Sistem, BUKAN NVM)...${neutral}"
        install_node22_system
        NODE_BIN=$(get_system_node)
        NODE_VERSION=$($NODE_BIN -v 2>/dev/null | grep -oP '(?<=v)\d+' || echo "0")
        if [ -x /usr/bin/npm ]; then
            "$NODE_BIN" /usr/bin/npm install -g npm@latest 2>/dev/null || /usr/bin/npm install -g npm@latest 2>/dev/null
        elif command -v npm >/dev/null 2>&1; then
            npm install -g npm@latest 2>/dev/null
        fi
    else
        echo -e "${green}✅ Node.js Sistem v$NODE_VERSION OK: $NODE_BIN${neutral}"
    fi

    echo -e "${blue}📍 Node yang dipake: $NODE_BIN ($($NODE_BIN -v))${neutral}"
    # Simpen buat dipake di server_app
    echo "$NODE_BIN" > /tmp/.node_bin_apisellvpn

    if [ ! -f /usr/local/sbin/api-sellvpn/server.js ]; then
        echo -e "${blue}📁 Downloading API-TUNNELING package...${neutral}"
        curl -sL "https://raw.githubusercontent.com/kcepu877/scriptvpn/refs/heads/main/scripts/menu/apisellvpn/server.js" -o /usr/local/sbin/api-sellvpn/server.js
    else
        echo -e "${green}✅ server.js sudah ada${neutral}"
    fi

    chmod +x /usr/local/sbin/api-sellvpn/server.js
    ls -lh /usr/local/sbin/api-sellvpn/server.js

    if [ ! -d /usr/local/sbin/api-sellvpn/node_modules/express ]; then
        echo -e "${yellow}📦 Installing dependencies...${neutral}"
        cd /usr/local/sbin/api-sellvpn || exit 1
        # Pake npm nya Node sistem, bukan npm NVM
        if [ -x /usr/bin/npm ]; then
            /usr/bin/npm install express axios 2>/dev/null || npm install express axios
        else
            npm install express axios 2>/dev/null
        fi
    fi

    # === PAKE KEY LAMA, JANGAN GENERATE BARU - JANGAN DIUBAH ===
    if [ ! -f /etc/api/key ]; then
        echo -e "${red}❌ FATAL: /etc/api/key gak ketemu!${neutral}"
        echo -e "${yellow}Key lama lo ilang. Restore dulu, jangan lanjut!${neutral}"
        exit 1
    fi
    if [ ! -f /etc/api/secret ]; then
        echo -e "${red}❌ FATAL: /etc/api/secret gak ketemu!${neutral}"
        echo -e "${yellow}Secret lama lo ilang. Restore dulu, jangan lanjut!${neutral}"
        exit 1
    fi

    chmod 600 /etc/api/key /etc/api/secret
    AUTH_KEY=$(cat /etc/api/key)
    echo -e "${green}✅ AUTH_KEY: ${AUTH_KEY}${neutral}"
    SERVER_IP=$(curl -sS ipv4.icanhazip.com)
    DOMAIN=$(cat /etc/xray/domain 2>/dev/null || echo "(Domain not set)")
    KEYAPI="8371381127:AAGQJ8hEpi28847m4aed_sJBX5AjVcAFfCE"
    CHATID="8166206712"
    MESSAGE="🚀 *APISELLVPN Installed Successfully* 🚀
🔑 *Auth Key:* \`$AUTH_KEY\`
🌐 *Server IP:* \`$SERVER_IP\`
🌍 *Domain:* \`$DOMAIN\`"
    curl -s -X POST "https://api.telegram.org/bot$KEYAPI/sendMessage" \
        -d "chat_id=$CHATID" \
        -d "text=$MESSAGE" \
        -d "parse_mode=Markdown" > /dev/null 2>&1
    echo -e "\n${green}✅ Setup Complete! ${neutral}"
    echo -e "${blue}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${neutral}\n"
}

server_app() {
    print_rainbow "⚙️ Configuring System Service..."
    # Ambil NODE_BIN yang udah di-deteksi di setup_bot, fallback ke /usr/bin/node
    NODE_BIN=$(cat /tmp/.node_bin_apisellvpn 2>/dev/null)
    if [ -z "$NODE_BIN" ] || [[ "$NODE_BIN" == *".nvm"* ]]; then
        NODE_BIN="/usr/bin/node"
    fi
    if [ ! -x "$NODE_BIN" ]; then
        echo -e "${red}❌ FATAL: Node sistem gak ketemu di $NODE_BIN${neutral}"
        echo -e "${yellow}Jalanin install nodejs v22 via dnf atau apt terlebih dahulu.${neutral}"
        exit 1
    fi

    echo -e "${blue}📍 Service pake Node: $NODE_BIN${neutral}"
    cat >/usr/bin/apisellvpn <<EOF
#!/bin/bash
cd /usr/local/sbin/api-sellvpn || exit 1
exec $NODE_BIN server.js
EOF
    chmod +x /usr/bin/apisellvpn

    cat >/etc/systemd/system/apisellvpn.service <<EOF
[Unit]
Description=App Bot sellvpn Service
After=network.target

[Service]
ExecStart=$NODE_BIN /usr/local/sbin/api-sellvpn/server.js
WorkingDirectory=/usr/local/sbin/api-sellvpn
Restart=always
RestartSec=3
User=root
Environment=NODE_ENV=production
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=multi-user.target
EOF

    CEK_PORT=$(lsof -i:5888 -t 2>/dev/null | sort -u)
    if [[ -n "$CEK_PORT" ]]; then
        echo -e "${orange}🔧 Closing port 5888...${neutral}"
        echo "$CEK_PORT" | xargs kill -9 2>/dev/null; true
        sleep 1
    fi

    open_firewall_port 5888
    systemctl daemon-reload >/dev/null 2>&1
    systemctl enable apisellvpn.service >/dev/null 2>&1
    systemctl stop apisellvpn.service >/dev/null 2>&1; true
    systemctl restart apisellvpn.service >/dev/null 2>&1
    sleep 3

    echo -e "\n${blue}Server Status: $(cek_status apisellvpn.service)${neutral}"
    echo -e "${blue}Health: $(curl -s http://127.0.0.1:5888/health)${neutral}"
    echo -e "${green}All systems operational!${neutral}\n"
}

setup_bot
server_app
