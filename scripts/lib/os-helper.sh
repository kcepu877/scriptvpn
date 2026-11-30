#!/usr/bin/env bash
# ========================================================
# Multi-OS Compatibility Layer (EL9/EL10 & Ubuntu/Debian)
# Project: Autoscript VPN by kcepu877
# ========================================================

if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  OS_ID="${ID,,}"
  OS_MAJOR="${VERSION_ID%%.*}"
  OS_PRETTY="${PRETTY_NAME:-${NAME:-Linux}}"
else
  OS_ID="unknown"
  OS_MAJOR="0"
  OS_PRETTY="Unknown Linux"
fi

case "$OS_ID" in
  ubuntu|debian) OS_FAMILY="debian" ;;
  *)             OS_FAMILY="rhel" ;;
esac

is_debian() { [[ "$OS_FAMILY" == "debian" ]]; }
is_rhel()   { [[ "$OS_FAMILY" == "rhel" ]]; }

# Pastikan user 'nginx' ada di Ubuntu agar /etc/nginx/nginx.conf ('user nginx;') valid
ensure_nginx_user() {
  if is_debian; then
    id -u nginx >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin --user-group nginx 2>/dev/null || true
    mkdir -p /var/lib/nginx /var/log/nginx /var/cache/nginx
    chown -R nginx:nginx /var/lib/nginx /var/log/nginx /var/cache/nginx 2>/dev/null || true
  fi
}

# Wrapper otomatis 'dnf' & 'yum' saat skrip berjalan di Ubuntu/Debian
if is_debian; then
  dnf() {
    local subcmd="${1:-}"
    case "$subcmd" in
      makecache)
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y >/dev/null 2>&1 || true
        return 0
        ;;
      config-manager)
        return 0
        ;;
      groupinstall)
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y >/dev/null 2>&1 || true
        apt-get install -y build-essential gcc make >/dev/null 2>&1 || true
        return 0
        ;;
      install)
        shift
        local pkgs=()
        local arg
        for arg in "$@"; do
          case "$arg" in
            -y|-q|--skip-broken|--nogpgcheck|--allowerasing) continue ;;
            http://*|https://*|*.rpm) continue ;;
            epel-release|oracle-epel-release*|dnf-plugins-core|policycoreutils|policycoreutils-python-utils) continue ;;
            python3-pyyaml) pkgs+=("python3-yaml") ;;
            zlib-devel) pkgs+=("zlib1g-dev") ;;
            libxcrypt-devel) pkgs+=("libcrypt-dev") ;;
            iptables-nft|iptables-services) pkgs+=("iptables" "iptables-persistent") ;;
            httpd) pkgs+=("apache2") ;;
            crond) pkgs+=("cron") ;;
            *) pkgs+=("$arg") ;;
          esac
        done
        [[ ${#pkgs[@]} -eq 0 ]] && return 0
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y >/dev/null 2>&1 || true
        apt-get install -y "${pkgs[@]}" >/dev/null 2>&1 || true
        return 0
        ;;
      *)
        return 0
        ;;
    esac
  }

  yum() { dnf "$@"; }

  # Wrapper otomatis 'firewall-cmd' -> UFW + iptables di Ubuntu/Debian
  firewall-cmd() {
    local action="" port_spec="" fwd_spec="" iface=""
    for arg in "$@"; do
      case "$arg" in
        --add-port=*)         action="add-port"; port_spec="${arg#--add-port=}" ;;
        --remove-port=*)      action="remove-port"; port_spec="${arg#--remove-port=}" ;;
        --add-masquerade)     action="masquerade" ;;
        --add-forward-port=*) action="add-fwd"; fwd_spec="${arg#--add-forward-port=}" ;;
        --remove-forward-port=*) action="del-fwd"; fwd_spec="${arg#--remove-forward-port=}" ;;
        --add-interface=*)    action="add-iface"; iface="${arg#--add-interface=}" ;;
        --reload)             action="reload" ;;
      esac
    done

    case "$action" in
      add-port)
        local p="${port_spec%/*}"
        local proto="${port_spec#*/}"
        [[ "$p" == *"-"* ]] && return 0
        command -v ufw >/dev/null 2>&1 && ufw allow "${p}/${proto}" >/dev/null 2>&1 || true
        iptables -C INPUT -p "$proto" --dport "$p" -j ACCEPT 2>/dev/null || \
          iptables -I INPUT -p "$proto" --dport "$p" -j ACCEPT 2>/dev/null || true
        ;;
      remove-port)
        local p="${port_spec%/*}"
        local proto="${port_spec#*/}"
        [[ "$p" == *"-"* ]] && return 0
        command -v ufw >/dev/null 2>&1 && ufw delete allow "${p}/${proto}" >/dev/null 2>&1 || true
        iptables -D INPUT -p "$proto" --dport "$p" -j ACCEPT 2>/dev/null || true
        ;;
      masquerade)
        local wan_if
        wan_if=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
        [[ -z "$wan_if" ]] && wan_if="eth0"
        iptables -t nat -C POSTROUTING -o "$wan_if" -j MASQUERADE 2>/dev/null || \
          iptables -t nat -A POSTROUTING -o "$wan_if" -j MASQUERADE 2>/dev/null || true
        ;;
      add-fwd)
        # Format: port=53:proto=udp:toport=5300
        local fp tp pr
        fp=$(echo "$fwd_spec" | sed -n 's/.*port=\([0-9]*\).*/\1/p')
        tp=$(echo "$fwd_spec" | sed -n 's/.*toport=\([0-9]*\).*/\1/p')
        pr=$(echo "$fwd_spec" | sed -n 's/.*proto=\([a-z]*\).*/\1/p')
        [[ -n "$fp" && -n "$tp" && -n "$pr" ]] && {
          iptables -t nat -C PREROUTING -p "$pr" --dport "$fp" -j REDIRECT --to-ports "$tp" 2>/dev/null || \
            iptables -t nat -A PREROUTING -p "$pr" --dport "$fp" -j REDIRECT --to-ports "$tp" 2>/dev/null || true
        }
        ;;
      del-fwd)
        local fp tp pr
        fp=$(echo "$fwd_spec" | sed -n 's/.*port=\([0-9]*\).*/\1/p')
        tp=$(echo "$fwd_spec" | sed -n 's/.*toport=\([0-9]*\).*/\1/p')
        pr=$(echo "$fwd_spec" | sed -n 's/.*proto=\([a-z]*\).*/\1/p')
        [[ -n "$fp" && -n "$tp" && -n "$pr" ]] && {
          iptables -t nat -D PREROUTING -p "$pr" --dport "$fp" -j REDIRECT --to-ports "$tp" 2>/dev/null || true
        }
        ;;
      add-iface)
        [[ "$iface" == "lo" ]] && {
          iptables -C INPUT -i lo -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i lo -j ACCEPT 2>/dev/null || true
        }
        ;;
      reload)
        if command -v ufw >/dev/null 2>&1; then
          ufw default deny incoming >/dev/null 2>&1 || true
          ufw default allow outgoing >/dev/null 2>&1 || true
          ufw --force enable >/dev/null 2>&1 || true
        fi
        command -v netfilter-persistent >/dev/null 2>&1 && netfilter-persistent save >/dev/null 2>&1 || true
        ;;
    esac
    return 0
  }

  # Wrapper systemctl agar nama service sshd/crond/firewalld otomatis dipetakan
  systemctl() {
    local args=()
    local arg
    for arg in "$@"; do
      case "$arg" in
        sshd|sshd.service)   args+=("ssh") ;;
        crond|crond.service) args+=("cron") ;;
        httpd|httpd.service) args+=("apache2") ;;
        firewalld|firewalld.service) return 0 ;;
        *) args+=("$arg") ;;
      esac
    done
    command systemctl "${args[@]}"
  }
fi
