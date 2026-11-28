#!/bin/bash
set -e

DIR="/usr/local/sbin/apisellvpn"
mkdir -p "$DIR" && cd "$DIR"

# 1. Install Node kalo belum ada (AlmaLinux pake dnf)
if ! command -v node >/dev/null 2>&1; then
  dnf install -y epel-release
  curl -fsSL https://rpm.nodesource.com/setup_20.x | bash -
  dnf install -y nodejs
fi
node -v

# 2. Bikin package.json
cat > package.json <<'EOF'
{
  "name": "apisellvpn",
  "version": "1.0.0",
  "main": "server.js",
  "scripts": { "start": "node server.js" },
  "dependencies": { "axios": "^1.7.0", "express": "^4.19.0" }
}
EOF

# 3. Install dependensi
npm install

# 4. Cek key/secret
mkdir -p /usr/api
[ -f /usr/api/key ] || echo "CHANGE_ME_TOKEN" > /usr/api/key
[ -f /usr/api/secret ] || echo "CHANGE_ME_SECRET" > /usr/api/secret
chmod 600 /usr/api/key /usr/api/secret

# 5. Aktifkan & buka port 5888 di firewall / SELinux
if command -v firewall-cmd >/dev/null 2>&1; then
  systemctl enable --now firewalld 2>/dev/null || true
  ACTIVE_ZONE=$(firewall-cmd --get-default-zone 2>/dev/null || echo "public")
  firewall-cmd --permanent --zone="${ACTIVE_ZONE}" --add-port=5888/tcp 2>/dev/null || true
  firewall-cmd --permanent --add-port=5888/tcp 2>/dev/null || true
  firewall-cmd --reload 2>/dev/null || true
fi

if command -v iptables >/dev/null 2>&1 && ! systemctl is-active --quiet firewalld 2>/dev/null; then
  if ! iptables -C INPUT -p tcp --dport 5888 -j ACCEPT 2>/dev/null; then
    iptables -I INPUT 1 -p tcp --dport 5888 -j ACCEPT 2>/dev/null || true
  fi
fi

if command -v semanage >/dev/null 2>&1; then
  semanage port -a -t http_port_t -p tcp 5888 2>/dev/null || \
  semanage port -m -t http_port_t -p tcp 5888 2>/dev/null || true
fi

# 6. Bikin service biar idup terus + idup abis reboot
NODE_BIN=$(which node)
cat > /etc/systemd/system/apisellvpn.service <<EOF
[Unit]
Description=apisellvpn HMAC
After=network.target

[Service]
Type=simple
WorkingDirectory=/usr/local/sbin/apisellvpn/
ExecStart=$NODE_BIN server.js
Restart=always
RestartSec=3
User=root

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable apisellvpn

# 7. BIKIN PERINTAH start apisellvpn
cat > /usr/local/bin/start <<'EOF'
#!/bin/bash
if [ "$1" == "apisellvpn" ]; then
  systemctl restart apisellvpn; sleep 1
  systemctl status apisellvpn --no-pager | head -n 12
  echo "--- HEALTH ---"
  curl -s http://127.0.0.1:5888/health; echo ""
else
  echo "Pake: start apisellvpn"
fi
EOF
chmod +x /usr/local/bin/start

# 8. Cron backup biar gak mati
(crontab -l 2>/dev/null | grep -v apisellvpn; echo "* * * * * systemctl is-active --quiet apisellvpn || systemctl restart apisellvpn") | crontab -

echo "=== INSTALL SELESAI ==="
