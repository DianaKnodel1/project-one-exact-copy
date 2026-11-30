#!/usr/bin/env bash
# =============================================================================
# render-portal-nginx.sh — erzeugt /etc/nginx/conf.d/portal.conf
#
# Liesst die Domain-Liste (eine Domain pro Zeile) und baut daraus einen
# nginx-Block pro Domain mit eigenem HTTPS-Zertifikat. Firmen-Domains kommen
# einfach als neue Zeile in die Liste; das Portal erkennt die Firma selbst
# anhand der aufgerufenen Adresse.
#
# Aufruf:  bash scripts/render-portal-nginx.sh
#          DOMAINS_FILE=/opt/apps/portal/portal-domains.txt bash scripts/render-portal-nginx.sh
# =============================================================================
set -euo pipefail

DOMAINS_FILE="${DOMAINS_FILE:-/opt/apps/portal/portal-domains.txt}"
APP_PORT="${APP_PORT:-3000}"
ACME_ROOT="${ACME_ROOT:-/var/www/portal-acme}"
OUT_FILE="${OUT_FILE:-/etc/nginx/conf.d/portal.conf}"

[ -f "$DOMAINS_FILE" ] || {
  echo "Domain-Liste fehlt: $DOMAINS_FILE" >&2
  exit 1
}

# nginx-Version bestimmen: http2 hat ab 1.25.1 eine eigene Anweisung.
nginx_version() {
  nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1
}
NGINX_VER="$(nginx_version)"
HTTP2_LINE="listen 443 ssl http2;"
if [ -n "$NGINX_VER" ] && [ "$(printf '%s\n1.25.1\n' "$NGINX_VER" | sort -V | head -1)" = "1.25.1" ]; then
  HTTP2_LINE="listen 443 ssl;
    http2 on;"
fi

proxy_block() {
  cat <<EOF
    client_max_body_size 25m;
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 120s;
    location / {
        proxy_pass http://127.0.0.1:$APP_PORT;
    }
EOF
}

cert_domains=()
while IFS= read -r line; do
  d="$(printf '%s' "$line" | tr -d '[:space:]')"
  [ -z "$d" ] && continue
  case "$d" in
    \#*) continue ;;
  esac
  [[ "$d" =~ ^[A-Za-z0-9.-]+$ ]] || {
    echo "Ungueltiger Domain-Eintrag uebersprungen: $d" >&2
    continue
  }
  if [ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]; then
    cert_domains+=("$d")
  else
    echo "  ! Kein Zertifikat fuer $d – HTTPS-Block wird erst nach certbot geschrieben." >&2
  fi
done < "$DOMAINS_FILE"

if [ "${#cert_domains[@]}" -eq 0 ]; then
  echo "Kein einziges HTTPS-Zertifikat vorhanden. Zuerst Zertifikate anfordern." >&2
  exit 1
fi

FIRST="${cert_domains[0]}"
tmp="$(mktemp)"
{
  echo "# erzeugt von scripts/render-portal-nginx.sh – bitte nicht von Hand editieren"
  echo "# Domain-Liste: $DOMAINS_FILE"
  echo
  echo "server {"
  echo "    listen 80 default_server;"
  echo "    listen [::]:80 default_server;"
  echo "    server_name _;"
  echo
  echo "    location /.well-known/acme-challenge/ {"
  echo "        root $ACME_ROOT;"
  echo "    }"
  echo
  proxy_block
  echo "}"
  echo
  for d in "${cert_domains[@]}"; do
    echo "server {"
    echo "    $HTTP2_LINE"
    echo "    listen [::]:443 ssl;"
    echo "    server_name $d;"
    echo "    ssl_certificate /etc/letsencrypt/live/$d/fullchain.pem;"
    echo "    ssl_certificate_key /etc/letsencrypt/live/$d/privkey.pem;"
    echo "    ssl_protocols TLSv1.2 TLSv1.3;"
    echo
    proxy_block
    echo "}"
    echo
  done
  # Fallback fuer unbekannte Adressen: nimmt das Zertifikat der ersten Domain.
  echo "server {"
  echo "    ${HTTP2_LINE/ssl/ssl default_server}"
  echo "    listen [::]:443 ssl default_server;"
  echo "    server_name _;"
  echo "    ssl_certificate /etc/letsencrypt/live/$FIRST/fullchain.pem;"
  echo "    ssl_certificate_key /etc/letsencrypt/live/$FIRST/privkey.pem;"
  echo "    ssl_protocols TLSv1.2 TLSv1.3;"
  echo
  proxy_block
  echo "}"
} > "$tmp"

install -m 644 "$tmp" "$OUT_FILE"
rm -f "$tmp"
nginx -t
systemctl reload nginx
echo "  ✓ nginx eingerichtet: ${#cert_domains[@]} Domain(s) mit HTTPS"
