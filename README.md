Yang dilakukan skrip:
Validasi compose (docker compose config -q); kalau invalid, tampilkan backup: docker-compose.yml.bak.<timestamp>.
Stop container nginx, issue cert per domain dengan standalone (bind host :80), lalu start & reload nginx.
Tulis site nginx/sites-available/*.conf untuk HTTPS:
HTTP → redirect ke HTTPS
443 → reverse proxy ke Odoo + longpolling.

Buat renew script ~/odoo18/ssl_renew_standalone.sh dan instruksi cron 03:30.

Tes cepat
curl -I https://sub1.domain.tld
curl -I https://sub2.domain.tld
curl -I https://sub3.domain.tld

Cara pakai
# Pastikan stack v3.6 sudah jalan (HTTP) dan DNS A record mengarah ke IP VPS
# Pastikan port 80/443 terbuka (UFW + firewall provider). Matikan proxy Cloudflare sementara kalau ada.

# Jalankan (ganti email & domain Anda):
sudo bash ssl_setup_nginx_standalone_for_v3.6.sh you@domain.com \
  sub1.domain.tld sub2.domain.tld sub3.domain.tld
