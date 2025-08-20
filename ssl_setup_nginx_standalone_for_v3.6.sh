#!/bin/bash
# ssl_setup_nginx_standalone_for_v3.6.sh
# Enable HTTPS (Let's Encrypt, standalone) for Odoo nginx container from installer v3.6 (no SSL).
#
# Usage:
#   sudo bash ssl_setup_nginx_standalone_for_v3.6.sh you@example.com sand1.kibarsys.com [sand2.domain] [sand3.domain]
#
# What it does:
#   - Rewrites ONLY the nginx service block in docker-compose.yml to add:
#       * ./nginx/ssl:/etc/nginx/ssl
#       * ports: "80:80" and "443:443"
#   - Issues certs via certbot container (standalone, binds host :80 while nginx is stopped)
#   - Writes HTTPS site files (HTTP -> HTTPS redirect, 443 proxy + longpolling)
#   - Restarts nginx and tests config
#   - Creates renew script + sample cron
#
set -euo pipefail

EMAIL="${1:-}"
D1="${2:-}"
D2="${3:-}"
D3="${4:-}"

if [ -z "$EMAIL" ] || [ -z "$D1" ]; then
  echo "Usage: sudo bash $0 you@example.com sand1.domain [sand2.domain] [sand3.domain]"
  exit 1
fi

USER_TARGET="salam"
BASE_DIR="/home/${USER_TARGET}/odoo18"
COMPOSE="${BASE_DIR}/docker-compose.yml"
NGX_DIR="${BASE_DIR}/nginx"
SSL_DIR="${NGX_DIR}/ssl"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
ok(){ echo -e "${GREEN}$1${NC}"; }
warn(){ echo -e "${YELLOW}$1${NC}"; }
fail(){ echo -e "${RED}$1${NC}"; }

need(){ command -v "$1" >/dev/null 2>&1 || { fail "Missing dependency: $1"; exit 1; }; }

need docker
need awk
need sed

[ -f "$COMPOSE" ] || { fail "Compose not found: $COMPOSE"; exit 1; }
mkdir -p "$NGX_DIR/sites-available" "$SSL_DIR"

# 0) UFW: allow 80/443 if available
if command -v ufw >/dev/null 2>&1; then
  ufw allow 80  >/dev/null 2>&1 || true
  ufw allow 443 >/dev/null 2>&1 || true
fi

# 1) Rewrite nginx service block ONLY (safe for v3.6 layout)
warn "[compose] rewriting nginx service block with SSL mapping + 443"
TS=$(date +%s)
cp "$COMPOSE" "$COMPOSE.bak.$TS"

awk '
BEGIN{in_nginx=0}
/^  nginx:/ && in_nginx==0 {
  in_nginx=1
  print "  nginx:"
  print "    image: nginx:alpine"
  print "    container_name: odoo18_nginx"
  print "    depends_on:"
  print "      - odoo_sand1"
  print "      - odoo_sand2"
  print "      - odoo_sand3"
  print "    environment:"
  print "      TZ: Asia/Jakarta"
  print "    volumes:"
  print "      - ./nginx/nginx.conf:/etc/nginx/nginx.conf"
  print "      - ./nginx/sites-available:/etc/nginx/sites-available"
  print "      - ./nginx/ssl:/etc/nginx/ssl"
  print "      - ./logs/nginx:/var/log/nginx"
  print "    ports:"
  print "      - \"80:80\""
  print "      - \"443:443\""
  print "    restart: unless-stopped"
  print "    networks: [odoo_network]"
  next
}
# Stop skipping when we hit top-level volumes: or networks: (no indentation)
in_nginx==1 && (/^volumes:/ || /^networks:/) {
  in_nginx=0
  print $0
  next
}
in_nginx==1 { next }
{ print }
' "$COMPOSE" > "$COMPOSE.tmp" && mv "$COMPOSE.tmp" "$COMPOSE"

# 2) Validate compose strictly
if ! docker compose -f "$COMPOSE" config -q; then
  nl -ba "$COMPOSE" | sed -n '1,260p'
  fail "Invalid docker-compose.yml after nginx rewrite. Backup at: $COMPOSE.bak.$TS"
fi
ok "[compose] OK (nginx block rewritten). Backup: $COMPOSE.bak.$TS"

# 3) Ensure host port 80 is free for standalone (no host nginx). Allow docker bind.
if ss -ltnp 2>/dev/null | grep -qE 'LISTEN.+:80\s'; then
  if ! ss -ltnp 2>/dev/null | grep -E 'LISTEN.+:80\s' | grep -qi docker; then
    fail "Port 80 is used by a host process (non-Docker). Free it (purge host nginx) and re-run."
    echo "  Tip: sudo apt purge nginx nginx-common nginx-core -y && sudo apt autoremove -y"
    exit 1
  fi
fi

# Helper to write HTTPS site
write_site(){
  local domain="$1"
  local instance="$2"   # sand1|sand2|sand3
  local up="odoo_${instance}"
  local uplp="odoo_${instance}_lp"
  local f="$NGX_DIR/sites-available/${instance}.conf"
  cat > "$f" <<SITE
map \$http_upgrade \$connection_upgrade { default upgrade; '' close; }

# HTTP redirect to HTTPS
server {
  listen 80;
  server_name ${domain};
  return 301 https://\$host\$request_uri;
}

# HTTPS reverse proxy
server {
  listen 443 ssl http2;
  server_name ${domain};

  ssl_certificate     /etc/nginx/ssl/live/${domain}/fullchain.pem;
  ssl_certificate_key /etc/nginx/ssl/live/${domain}/privkey.pem;

  add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
  add_header X-Frame-Options "SAMEORIGIN" always;
  add_header X-Content-Type-Options "nosniff" always;
  add_header X-XSS-Protection "1; mode=block" always;

  proxy_read_timeout 720s;
  proxy_connect_timeout 720s;
  proxy_send_timeout 720s;

  access_log /var/log/nginx/${instance}_access.log;
  error_log  /var/log/nginx/${instance}_error.log;

  location /longpolling {
    proxy_pass http://${uplp};
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Real-IP \$remote_addr;
  }

  location / {
    proxy_pass http://${up};
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Host \$host;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_redirect off;
  }

  location ~* /web/static/ {
    proxy_cache_valid 200 90m;
    proxy_buffering on;
    expires 10d;
    proxy_pass http://${up};
  }
}
SITE
  ok "[nginx] wrote $f"
}

# 4) Stop nginx container + issue certs (standalone)
issue_cert(){
  local domain="$1"
  echo -e "${YELLOW}[certbot] issuing certificate for ${domain} (standalone on :80)${NC}"
  docker compose -f "$COMPOSE" stop nginx >/dev/null 2>&1 || true
  docker run --rm -p 80:80 -v "${SSL_DIR}:/etc/letsencrypt" \
    certbot/certbot:v2.11.0 certonly --standalone --preferred-challenges http \
      -d "${domain}" --email "${EMAIL}" --agree-tos --no-eff-email --non-interactive || {
        fail "[certbot] failed for ${domain}. Check DNS A record & port 80 reachability."
        exit 1
      }
  ok "[certbot] done: ${domain}"
}

issue_cert "$D1"
[ -n "$D2" ] && issue_cert "$D2" || true
[ -n "$D3" ] && issue_cert "$D3" || true

# 5) Write site files for each domain
write_site "$D1" "sand1"
[ -n "$D2" ] && write_site "$D2" "sand2" || true
[ -n "$D3" ] && write_site "$D3" "sand3" || true

# 6) Start + test nginx
docker compose -f "$COMPOSE" up -d nginx
sleep 2
docker compose -f "$COMPOSE" exec -T nginx nginx -t
docker compose -f "$COMPOSE" exec -T nginx nginx -s reload || true
ok "HTTPS active for provided domains."

# 7) Create renew script + cron sample
RENEW="${BASE_DIR}/ssl_renew_standalone.sh"
cat > "$RENEW" <<'SH'
#!/bin/bash
set -euo pipefail
BASE_DIR="/home/salam/odoo18"
SSL_DIR="$BASE_DIR/nginx/ssl"
COMPOSE="$BASE_DIR/docker-compose.yml"

docker compose -f "$COMPOSE" stop nginx || true
docker run --rm -p 80:80 -v "$SSL_DIR:/etc/letsencrypt" \
  certbot/certbot:v2.11.0 renew --standalone --preferred-challenges http --quiet || true
docker compose -f "$COMPOSE" up -d nginx
sleep 2
docker compose -f "$COMPOSE" exec -T nginx nginx -s reload || true
SH
chmod +x "$RENEW"
ok "Renew script created: $RENEW"

echo
ok "Add to crontab (03:30 daily):"
echo '  (crontab -l 2>/dev/null; echo "30 3 * * * /home/salam/odoo18/ssl_renew_standalone.sh >> /home/salam/odoo18/logs/nginx/ssl_renew.log 2>&1") | crontab -'
echo
ok "Done. Test with:  curl -I https://$D1"
[ -n "$D2" ] && echo -e "${GREEN}And:            curl -I https://$D2${NC}" || true
[ -n "$D3" ] && echo -e "${GREEN}And:            curl -I https://$D3${NC}" || true
