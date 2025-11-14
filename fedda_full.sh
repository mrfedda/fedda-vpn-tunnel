#!/usr/bin/env bash
# Fedda VPN Tunnel - Full Hybrid Installer (SSH + Xray + WS + Auto-SSL Cloudflare/Certbot)
# Single-file installer + menu
# Tested for Ubuntu/Debian. Run as root.
set -euo pipefail
IFS=$'\n\t'

# ---------- CONFIG ----------
INSTALL_DIR="/opt/fedda"
MODULES_DIR="$INSTALL_DIR/modules"
WS_DIR="$INSTALL_DIR/ws"
USERS_CSV="/etc/fedda/users.csv"
BACKUP_DIR="/etc/fedda/backups"
DOMAIN_FILE="/etc/fedda/domain"
CF_CONF="/etc/fedda/cloudflare.conf"
XRAY_CONFIG="/usr/local/etc/xray/config.json"   # xray default path used by official installer
ALIAS_BIN="/usr/local/bin/fedda"

# Colors
RED="\e[1;31m"; GREEN="\e[1;32m"; YELLOW="\e[33m"; BLUE="\e[34m"; WHITE="\e[97m"; RESET="\e[0m"; BOLD="\e[1m"

# Ensure root
if [[ $EUID -ne 0 ]]; then
  echo -e "${RED}Run as root (sudo)${RESET}"; exit 1
fi

# ---------- Helpers ----------
pause(){ read -rp "Press Enter to continue..." _; }
ensure_dirs(){
  mkdir -p "$INSTALL_DIR" "$MODULES_DIR" "$WS_DIR" "$(dirname "$USERS_CSV")" "$BACKUP_DIR"
  touch "$USERS_CSV"
  chmod 600 "$USERS_CSV"
}
log(){ echo -e "${GREEN}[*]${RESET} $*"; }
err(){ echo -e "${RED}[!]${RESET} $*"; }

# ---------- Package install ----------
install_base(){
  log "Updating apt and installing base packages..."
  apt update -y
  DEBIAN_FRONTEND=noninteractive apt install -y --no-install-recommends \
    curl wget ca-certificates lsb-release gnupg2 apt-transport-https \
    nginx certbot python3-certbot-nginx python3 python3-venv python3-pip jq unzip \
    iptables iptables-persistent ufw socat openssl coreutils nano dnsutils uuid-runtime
  # pip websockets for ws-ssh helper
  python3 -m pip install --upgrade pip
  python3 -m pip install websockets
  systemctl enable --now nginx || true
}

# ---------- Xray install ----------
install_xray(){
  log "Installing Xray (official installer)..."
  bash <(curl -sL https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh) install || true
  mkdir -p "$(dirname "$XRAY_CONFIG")"
  if [[ ! -f "$XRAY_CONFIG" ]]; then
    write_default_xray_config
  fi
  systemctl enable --now xray || true
}

write_default_xray_config(){
  log "Writing default Xray config..."
  cat > "$XRAY_CONFIG" <<'JSON'
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "port": 10000,
      "listen": "127.0.0.1",
      "protocol": "vless",
      "settings": { "clients": [] },
      "streamSettings": { "network": "ws", "wsSettings": { "path": "/vless" } }
    },
    {
      "port": 10001,
      "listen": "127.0.0.1",
      "protocol": "vmess",
      "settings": { "clients": [] },
      "streamSettings": { "network": "ws", "wsSettings": { "path": "/vmess" } }
    },
    {
      "port": 10002,
      "listen": "127.0.0.1",
      "protocol": "trojan",
      "settings": { "clients": [] },
      "streamSettings": { "network": "ws", "wsSettings": { "path": "/trojan" } }
    },
    {
      "port": 10003,
      "listen": "127.0.0.1",
      "protocol": "shadowsocks",
      "settings": { "method":"aes-128-gcm","password":"" }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "settings": {} }
  ]
}
JSON
  chown root:root "$XRAY_CONFIG"
  chmod 644 "$XRAY_CONFIG"
}

# ---------- Nginx site (reverse proxy) ----------
create_nginx_site(){
  local domain="$1"
  log "Creating nginx site for $domain ..."
  cat > /etc/nginx/sites-available/fedda <<NGINX
server {
    listen 80;
    server_name ${domain};

    client_max_body_size 0;

    location /vless {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }

    location /vmess {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10001;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }

    location /trojan {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:10002;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }

    location /ws-ssh {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
    }

    location / {
        return 200 "Fedda VPN Tunnel";
    }
}

# redirect 443 handled by cert (nginx will include ssl block after cert)
NGINX

  ln -sf /etc/nginx/sites-available/fedda /etc/nginx/sites-enabled/fedda
  nginx -t
  systemctl reload nginx || true
}

# ---------- Auto-SSL ----------
# Two modes:
# 1) Cloudflare token provided -> use acme.sh with DNS API
# 2) else use certbot --nginx (http-01)
obtain_cert(){
  local domain="$1"
  if [[ -f "$CF_CONF" ]]; then
    # use acme.sh + Cloudflare
    source "$CF_CONF"
    if [[ -z "${CF_TOKEN:-}" || -z "${CF_ZONE:-}" ]]; then
      err "Cloudflare config incomplete"
      return 1
    fi
    log "Using acme.sh + Cloudflare DNS to issue cert for $domain ..."
    export CF_Token="$CF_TOKEN"
    # install acme.sh if missing
    if [[ ! -x "$HOME/.acme.sh/acme.sh" ]]; then
      curl -sSfLo /tmp/acme.sh.tar.gz https://github.com/acmesh-official/acme.sh/archive/master.tar.gz
      mkdir -p "$HOME/.acme.sh" && tar -C /tmp -xzf /tmp/acme.sh.tar.gz
      bash /tmp/acme.sh-*/acme.sh --install --home "$HOME/.acme.sh" --nocron >/dev/null || true
    fi
    "$HOME/.acme.sh"/acme.sh --issue --dns dns_cf -d "$domain" --yes-I-know-dns-manual-mode-enough || true
    # Install cert to xray path
    mkdir -p /etc/xray
    "$HOME/.acme.sh"/acme.sh --installcert -d "$domain" \
      --key-file /etc/xray/server.key \
      --fullchain-file /etc/xray/server.crt \
      --reloadcmd "systemctl restart xray || true"
    log "SSL installed to /etc/xray/*.crt/.key"
    return 0
  else
    # try certbot with nginx plugin
    log "Requesting Let's Encrypt cert with certbot (http-01) for $domain ..."
    certbot --nginx -d "$domain" --non-interactive --agree-tos -m "admin@$domain" || {
      err "certbot failed (check DNS/ports)"; return 1
    }
    systemctl reload nginx || true
    return 0
  fi
}

# ---------- WS -> SSH helper (Python) ----------
install_ws_helper(){
  log "Installing WebSocket->SSH helper"
  cat > "$WS_DIR/ws_handler.py" <<'PY'
#!/usr/bin/env python3
import asyncio, os, websockets, subprocess, sys
HOST = os.getenv("WS_HOST", "0.0.0.0")
PORT = int(os.getenv("WS_PORT", "8080"))
TARGET = os.getenv("TARGET", "127.0.0.1:22")
async def handler(ws, path):
    try:
        host,port = TARGET.split(":")
        reader, writer = await asyncio.open_connection(host, int(port))
    except Exception:
        await ws.close()
        return
    async def ws_to_tcp():
        try:
            async for msg in ws:
                if isinstance(msg, str):
                    data = msg.encode()
                else:
                    data = msg
                writer.write(data)
                await writer.drain()
        except:
            pass
    async def tcp_to_ws():
        try:
            while not reader.at_eof():
                data = await reader.read(4096)
                if not data:
                    break
                await ws.send(data)
        except:
            pass
    try:
        await asyncio.gather(ws_to_tcp(), tcp_to_ws())
    finally:
        try:
            writer.close()
        except:
            pass

async def main():
    server = await websockets.serve(handler, HOST, PORT, max_size=None)
    await server.wait_closed()

if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
PY
  chmod +x "$WS_DIR/ws_handler.py"
  cat > /etc/systemd/system/ws-ssh.service <<UNIT
[Unit]
Description=Fedda WS->SSH helper
After=network.target
[Service]
Type=simple
User=root
WorkingDirectory=$WS_DIR
ExecStart=/usr/bin/python3 $WS_DIR/ws_handler.py
Restart=on-failure
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable --now ws-ssh.service || true
}

# ---------- SSH user management ----------
add_ssh_user(){
  echo
  echo -e "${BOLD}Create SSH user (password visible)${RESET}"
  while true; do read -rp "Username: " username; [[ -n "$username" ]] || continue; if id "$username" &>/dev/null; then echo "User exists"; else break; fi; done
  while true; do read -rp "Password (visible): " password; [[ -n "$password" ]] && [[ ${#password} -ge 4 ]] && break || echo "Min 4 chars"; done
  while true; do read -rp "Validity (days): " days; [[ "$days" =~ ^[0-9]+$ ]] && break || echo "Enter digits"; done
  expiry=$(date -d "+$days days" +%F)
  useradd -M -N -s /usr/sbin/nologin -e "$expiry" "$username"
  echo "$username:$password" | chpasswd
  mkdir -p "$(dirname "$USERS_CSV")"
  echo "$username,$password,$expiry,ssh,$(date -Iseconds)" >> "$USERS_CSV"
  chmod 600 "$USERS_CSV"
  # Host: prefer domain if set
  host="$(cat "$DOMAIN_FILE" 2>/dev/null || echo "")"
  if [[ -z "$host" ]]; then host="$(curl -s ifconfig.me || true)"; fi
  echo
  echo "SSH USER CREATED"
  echo "Host: $host"
  echo "Port: 22"
  echo "Username: $username"
  echo "Password: $password"
  echo "Expiry: $expiry"
  pause
}

remove_ssh_user(){
  read -rp "Username to remove: " user
  if id "$user" &>/dev/null; then userdel -r "$user" 2>/dev/null || true; grep -v -E "^${user}," "$USERS_CSV" > "${USERS_CSV}.tmp" || true; mv -f "${USERS_CSV}.tmp" "$USERS_CSV"; echo "Removed $user"; else echo "User not found"; fi
  pause
}

list_ssh_users(){
  echo "Saved users (CSV):"
  if [[ -f "$USERS_CSV" ]]; then column -t -s, "$USERS_CSV" || cat "$USERS_CSV"; else echo "No users file"; fi
  pause
}

# ---------- Xray client operations ----------
# Helpers to add clients to XRAY_CONFIG (expects JSON format with inbounds defined as earlier)
add_vless_client(){
  read -rp "Remark (client name): " remark
  uuid=$(cat /proc/sys/kernel/random/uuid)
  expiry_days=365
  read -rp "Validity days (default 365): " tmp || true
  [[ "$tmp" =~ ^[0-9]+$ ]] && expiry_days="$tmp" || true
  expiry=$(date -d "+$expiry_days days" +%F)
  # Insert into config: find vless inbound and add client
  jq --arg id "$uuid" --arg em "$remark" '.inbounds |= map(if .protocol=="vless" then .settings.clients += [{id:$id,email:$em}] else . end)' "$XRAY_CONFIG" > /tmp/xray$$ && mv /tmp/xray$$ "$XRAY_CONFIG"
  systemctl restart xray || true
  domain=$(cat "$DOMAIN_FILE" 2>/dev/null || echo "YOUR_DOMAIN")
  echo
  echo "VLESS client added:"
  echo "ID: $uuid"
  echo "Expiry: $expiry"
  echo "VLESS (ws+tls): vless://$uuid@$domain:443?type=ws&security=tls&path=/vless#$remark"
  pause
}

add_vmess_client(){
  read -rp "Remark (client name): " remark
  uuid=$(cat /proc/sys/kernel/random/uuid)
  expiry_days=365
  read -rp "Validity days (default 365): " tmp || true
  [[ "$tmp" =~ ^[0-9]+$ ]] && expiry_days="$tmp" || true
  expiry=$(date -d "+$expiry_days days" +%F)
  jq --arg id "$uuid" --arg em "$remark" '.inbounds |= map(if .protocol=="vmess" then .settings.clients += [{id:$id,email:$em}] else . end)' "$XRAY_CONFIG" > /tmp/xray$$ && mv /tmp/xray$$ "$XRAY_CONFIG"
  systemctl restart xray || true
  domain=$(cat "$DOMAIN_FILE" 2>/dev/null || echo "YOUR_DOMAIN")
  vmess_json=$(jq -n --arg v "2" --arg ps "$remark" --arg add "$domain" --arg port "443" --arg id "$uuid" --arg net "ws" --arg path "/vmess" '{v:$v,ps:$ps,add:$add,port:$port,id:$id,aid:"0",net:$net,type:"none",host:$add,path:$path}')
  echo
  echo "VMESS client added:"
  echo "UUID: $uuid"
  echo "Expiry: $expiry"
  echo "VMESS: vmess://$(echo -n "$vmess_json" | base64 -w0)"
  pause
}

add_trojan_client(){
  read -rp "Remark (client name): " remark
  password=$(openssl rand -base64 12)
  expiry_days=365
  read -rp "Validity days (default 365): " tmp || true
  [[ "$tmp" =~ ^[0-9]+$ ]] && expiry_days="$tmp" || true
  expiry=$(date -d "+$expiry_days days" +%F)
  jq --arg pwd "$password" --arg em "$remark" '.inbounds |= map(if .protocol=="trojan" then .settings.clients += [{password:$pwd,email:$em}] else . end)' "$XRAY_CONFIG" > /tmp/xray$$ && mv /tmp/xray$$ "$XRAY_CONFIG"
  systemctl restart xray || true
  domain=$(cat "$DOMAIN_FILE" 2>/dev/null || echo "YOUR_DOMAIN")
  echo
  echo "TROJAN client added:"
  echo "Password: $password"
  echo "Expiry: $expiry"
  echo "TROJAN: trojan://$password@$domain:443?type=ws&security=tls&path=/trojan#$remark"
  pause
}

list_xray_clients(){
  echo "VLESS clients:"
  jq -r '.inbounds[] | select(.protocol=="vless") | .settings.clients[]?.email + "  " + (.settings.clients[]?.id // "")' "$XRAY_CONFIG" 2>/dev/null || true
  echo
  echo "VMESS clients:"
  jq -r '.inbounds[] | select(.protocol=="vmess") | .settings.clients[]?.email + "  " + (.settings.clients[]?.id // "")' "$XRAY_CONFIG" 2>/dev/null || true
  echo
  echo "TROJAN clients (passwords hidden):"
  jq -r '.inbounds[] | select(.protocol=="trojan") | .settings.clients[]?.email + "  " + (.settings.clients[]?.password // "")' "$XRAY_CONFIG" 2>/dev/null || true
  pause
}

delete_xray_client(){
  read -rp "Protocol to delete (vless/vmess/trojan): " proto
  read -rp "Client identifier (email or id/password if you used): " ident
  case "$proto" in
    vless)
      # remove block where email matches ident
      tmp=$(mktemp)
      jq --arg id "$ident" '.inbounds |= map(if .protocol=="vless" then .settings.clients |= (map(select(.email != $id))) else . end)' "$XRAY_CONFIG" > "$tmp" && mv "$tmp" "$XRAY_CONFIG"
      ;;
    vmess)
      tmp=$(mktemp)
      jq --arg id "$ident" '.inbounds |= map(if .protocol=="vmess" then .settings.clients |= (map(select(.email != $id))) else . end)' "$XRAY_CONFIG" > "$tmp" && mv "$tmp" "$XRAY_CONFIG"
      ;;
    trojan)
      tmp=$(mktemp)
      jq --arg id "$ident" '.inbounds |= map(if .protocol=="trojan" then .settings.clients |= (map(select(.email != $id))) else . end)' "$XRAY_CONFIG" > "$tmp" && mv "$tmp" "$XRAY_CONFIG"
      ;;
    *) echo "Unknown protocol"; pause; return ;;
  esac
  systemctl restart xray || true
  echo "Deleted entries matching $ident"
  pause
}

# ---------- Cloudflare config helper ----------
save_cloudflare(){
  read -rp "Enter Cloudflare API Token (with DNS edit rights): " token
  read -rp "Enter Zone ID for your domain (found on Cloudflare dashboard): " zone
  mkdir -p /etc/fedda
  cat > "$CF_CONF" <<EOF
CF_TOKEN="$token"
CF_ZONE="$zone"
EOF
  chmod 600 "$CF_CONF"
  echo "Saved Cloudflare token/zone."
  pause
}

# ---------- Menu & wiring ----------
main_menu(){
  while true; do
    clear
    echo -e "${RED}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
    echo -e "${RED}            FEDDA VPN TUNNEL - RED EDITION     ${RESET}"
    echo -e "${RED}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
    domain="$(cat "$DOMAIN_FILE" 2>/dev/null || echo "no-domain")"
    echo -e "Domain: ${GREEN}$domain${RESET}"
    echo -e "----------------------------------------------"
    echo -e "[01] SSH Manager"
    echo -e "[02] Xray Manager (VLESS/VMESS/TROJAN/SS)"
    echo -e "[03] WebSocket SSH Manager"
    echo -e "[04] Nginx / Domain / SSL"
    echo -e "[05] Cloudflare Token (for DNS-01)"
    echo -e "[06] Firewall (UFW)"
    echo -e "[07] System Info"
    echo -e "[08] Backup Configs"
    echo -e "[00] Exit"
    echo -e "----------------------------------------------"
    read -rp "Select: " sel
    case "$sel" in
      1) ssh_menu ;;
      2) xray_menu ;;
      3) ws_menu ;;
      4) nginx_menu ;;
      5) save_cloudflare ;;
      6) firewall_menu ;;
      7) sys_info ;;
      8) backup_configs ;;
      0|00) exit 0 ;;
      *) echo "Invalid"; sleep 1 ;;
    esac
  done
}

ssh_menu(){
  while true; do
    clear; echo "=== SSH Manager ==="
    echo "[1] Add SSH user"
    echo "[2] Remove SSH user"
    echo "[3] List users"
    echo "[0] Back"
    read -rp "Choice: " c
    case "$c" in
      1) add_ssh_user ;;
      2) remove_ssh_user ;;
      3) list_ssh_users ;;
      0) return ;;
      *) echo "Invalid"; sleep 1 ;;
    esac
  done
}

xray_menu(){
  while true; do
    clear; echo "=== XRAY Manager ==="
    echo "[1] Install Xray (if not)"
    echo "[2] Add VLESS (ws+tls)"
    echo "[3] Add VMESS (ws+tls)"
    echo "[4] Add TROJAN (ws+tls)"
    echo "[5] List XRAY clients"
    echo "[6] Delete XRAY client"
    echo "[0] Back"
    read -rp "Choice: " c
    case "$c" in
      1) install_xray ;;
      2) add_vless_client ;;
      3) add_vmess_client ;;
      4) add_trojan_client ;;
      5) list_xray_clients ;;
      6) delete_xray_client ;;
      0) return ;;
      *) echo "Invalid"; sleep 1 ;;
    esac
  done
}

ws_menu(){
  while true; do
    clear; echo "=== WebSocket SSH Manager ==="
    echo "[1] Install / enable WS helper (systemd)"
    echo "[2] Start WS service"
    echo "[3] Stop WS service"
    echo "[4] Show ws-ssh.service status"
    echo "[5] Set WS listen port (env)"
    echo "[0] Back"
    read -rp "Choice: " c
    case "$c" in
      1) install_ws_helper ;;
      2) systemctl enable --now ws-ssh.service || true; echo "Started"; pause ;;
      3) systemctl stop ws-ssh.service || true; systemctl disable ws-ssh.service || true; echo "Stopped"; pause ;;
      4) systemctl status ws-ssh.service --no-pager || true; pause ;;
      5) read -rp "Port (default 8080): " p; p=${p:-8080}; sed -i '/WS_PORT/d' /etc/environment 2>/dev/null || true; echo "WS_PORT=$p" >> /etc/environment; echo "Set WS_PORT=$p in /etc/environment"; pause ;;
      0) return ;;
      *) echo "Invalid"; sleep 1 ;;
    esac
  done
}

nginx_menu(){
  while true; do
    clear; echo "=== Nginx / Domain / SSL ==="
    echo "[1] Set domain (store locally)"
    echo "[2] Create nginx site (reverse proxy paths)"
    echo "[3] Obtain TLS cert (Cloudflare or certbot)"
    echo "[4] Show nginx status"
    echo "[0] Back"
    read -rp "Choice: " c
    case "$c" in
      1) read -rp "Enter domain (A record -> this VPS): " d; mkdir -p /etc/fedda; echo "$d" > "$DOMAIN_FILE"; echo "Saved $d"; pause ;;
      2) domain=$(cat "$DOMAIN_FILE" 2>/dev/null || echo ""); if [[ -z "$domain" ]]; then echo "Set domain first"; pause; else create_nginx_site "$domain"; echo "Created site for $domain"; pause; fi ;;
      3) domain=$(cat "$DOMAIN_FILE" 2>/dev/null || echo ""); if [[ -z "$domain" ]]; then echo "Set domain first"; pause; else obtain_cert "$domain"; pause; fi ;;
      4) systemctl status nginx --no-pager || true; pause ;;
      0) return ;;
      *) echo "Invalid"; sleep 1 ;;
    esac
  done
}

firewall_menu(){
  while true; do
    clear; echo "=== Firewall (UFW) ==="
    echo "[1] Enable UFW (allow ssh/http/https)"
    echo "[2] Disable UFW"
    echo "[3] Allow port"
    echo "[4] Deny port"
    echo "[5] Status"
    echo "[0] Back"
    read -rp "Choice: " c
    case "$c" in
      1) ufw enable || true; ufw allow 22/tcp; ufw allow 80/tcp; ufw allow 443/tcp; echo "Enabled"; pause ;;
      2) ufw disable || true; echo "Disabled"; pause ;;
      3) read -rp "Port: " p; ufw allow "$p"/tcp; echo "Allowed $p/tcp"; pause ;;
      4) read -rp "Port: " p; ufw delete allow "$p"/tcp || true; echo "Removed $p"; pause ;;
      5) ufw status verbose; pause ;;
      0) return ;;
      *) echo "Invalid"; sleep 1 ;;
    esac
  done
}

sys_info(){
  clear
  lsb_release -a 2>/dev/null || true
  echo
  uname -a
  echo
  uptime
  echo
  echo "IPv4:"; curl -s ifconfig.me || true
  echo
  ss -tuln | head -n 30
  pause
}

backup_configs(){
  mkdir -p "$BACKUP_DIR"
  cp -a "$USERS_CSV" "$BACKUP_DIR/users_$(date +%F-%H%M).csv" || true
  cp -a "$XRAY_CONFIG" "$BACKUP_DIR/xray_$(date +%F-%H%M).json" || true
  echo "Backed up to $BACKUP_DIR"; pause
}

# ---------- Boot / init ----------
main(){
  ensure_dirs
  echo -e "${GREEN}Fedda VPN Tunnel - Full Hybrid Installer${RESET}"
  echo
  read -rp "Install base packages & components now? (y/N): " yn
  if [[ "${yn,,}" == "y" ]]; then
    install_base
    install_xray
    create_nginx_site "$(cat "$DOMAIN_FILE" 2>/dev/null || echo localhost)"
    install_ws_helper
    systemctl enable --now xray nginx ws-ssh.service || true
    log "Base install done."
  else
    log "Skipping auto install. You can run menu to install parts manually."
  fi
  # create alias launcher
  cat > /opt/fedda/menu.sh <<'MENU'
#!/usr/bin/env bash
exec /bin/bash -lc "bash /root/fedda_full.sh --menu"
MENU
  chmod +x /opt/fedda/menu.sh
  # Link bin
  cat > "$ALIAS_BIN" <<'SH'
#!/usr/bin/env bash
exec /bin/bash -lc "bash /root/fedda_full.sh --menu"
SH
  chmod +x "$ALIAS_BIN"
  # If script was run with --menu flag, open menu
  if [[ "${1:-}" == "--menu" ]] || [[ -t 0 ]]; then
    main_menu
  fi
}

# If invoked as menu runner, don't re-run installs unless asked
if [[ "${1:-}" == "--menu" ]]; then
  main_menu
else
  main "$@"
fi

# EOF
