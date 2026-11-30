#!/usr/bin/env bash
# =============================================================================
# setup-frontend-server.sh — Portal-Oberflaeche auf Server 1 (2. Instanz)
#
# Baut das Portal und liefert es ueber HTTPS aus. Die Anmeldungen und Daten
# liegen auf dem Backend-Server (Server 2); dieses Skript verbindet das Portal
# mit genau diesem Backend. Es werden keine Daten uebernommen.
#
# Vorbereitung auf Server 1:
#   1. Projekt nach /opt/apps/portal holen
#   2. Schluessel des Backends herueberholen (nur diese Datei, nur in eine Richtung):
#        scp root@BACKEND-IP:/opt/supabase/.instance-secrets /opt/apps/portal/.backend-secrets
#   3. laufen lassen:
#        PORTAL_DOMAIN=admin.example.de API_DOMAIN=api.example.de \
#        ADMIN_EMAIL=admin@example.de bash scripts/setup-frontend-server.sh
#
# Firmen-Domains spaeter:  bash scripts/add-portal-domain.sh portal.firmaxy.de
# Das Skript ist wiederholbar.
# =============================================================================
set -euo pipefail
umask 077

: "${PORTAL_DOMAIN:?PORTAL_DOMAIN fehlt (z. B. admin.example.de)}"
: "${API_DOMAIN:?API_DOMAIN fehlt (z. B. api.example.de) – das Backend auf Server 2}"
: "${ADMIN_EMAIL:?ADMIN_EMAIL fehlt (fuer HTTPS-Zertifikate)}"

for v in PORTAL_DOMAIN API_DOMAIN; do
  [[ "${!v}" =~ ^[A-Za-z0-9.-]+$ ]] || {
    echo "$v enthaelt ungueltige Zeichen." >&2
    exit 1
  }
done
[[ "$ADMIN_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || {
  echo "ADMIN_EMAIL ist keine gueltige E-Mail-Adresse." >&2
  exit 1
}
if [ "$(id -u)" -ne 0 ]; then
  echo "Bitte als root ausfuehren." >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$REPO_DIR/.env.server"
BACKEND_SECRETS="$REPO_DIR/.backend-secrets"
DOMAINS_FILE="$REPO_DIR/portal-domains.txt"
ACME_ROOT="/var/www/portal-acme"
APP_PORT="${APP_PORT:-3000}"
SERVICE="portal.service"

log()  { printf "\n\033[1;36m▸ %s\033[0m\n" "$*"; }
ok()   { printf "\n\033[1;32m  ✓ %s\033[0m\n" "$*"; }
warn() { printf "\n\033[1;33m  ! %s\033[0m\n" "$*"; }

# ---------------------------------------------------------------- pakete -----
log "1/7  Systempakete (Ubuntu/Debian oder AlmaLinux/Rocky)"
if command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq git curl unzip openssl ca-certificates nginx \
    certbot python3-certbot-nginx ufw rsync python3
elif command -v dnf >/dev/null; then
  dnf install -y -q epel-release || true
  dnf install -y -q git curl unzip openssl ca-certificates nginx \
    certbot python3-certbot-nginx firewalld rsync python3 tar
  setsebool -P httpd_can_network_connect 1 2>/dev/null || true
else
  echo "Weder apt noch dnf gefunden." >&2
  exit 1
fi
ok "Systempakete bereit"

if ! command -v bun >/dev/null; then
  log "2/7  Laufzeit fuer das Portal installieren"
  curl -fsSL https://bun.sh/install | bash >/dev/null 2>&1 || true
  if [ -x "$HOME/.bun/bin/bun" ]; then
    ln -sf "$HOME/.bun/bin/bun" /usr/local/bin/bun
  fi
fi
command -v bun >/dev/null || { echo "bun konnte nicht installiert werden." >&2; exit 1; }
ok "bun $(bun --version) bereit"

# ------------------------------------------------------- backend-schluessel --
log "3/7  Schluessel des Backends einlesen"
if [ ! -f "$BACKEND_SECRETS" ]; then
  echo "Die Datei $BACKEND_SECRETS fehlt." >&2
  echo "Sie enthaelt die Zugangsdaten des Backends von Server 2. Bitte dort holen:" >&2
  echo "  scp root@BACKEND-IP:/opt/supabase/.instance-secrets $BACKEND_SECRETS" >&2
  exit 1
fi
chmod 600 "$BACKEND_SECRETS"
# shellcheck disable=SC1090
. "$BACKEND_SECRETS"
[ -n "${ANON_KEY:-}" ] || { echo "ANON_KEY fehlt in $BACKEND_SECRETS." >&2; exit 1; }
[ -n "${SERVICE_ROLE_KEY:-}" ] || { echo "SERVICE_ROLE_KEY fehlt in $BACKEND_SECRETS." >&2; exit 1; }
ok "Backend-Schluessel erkannt"

log "4/7  Konfiguration des Portals schreiben"
cat > "$ENV_FILE" <<EOF
# erzeugt von scripts/setup-frontend-server.sh – Backend ist $API_DOMAIN
SUPABASE_URL=https://$API_DOMAIN
VITE_SUPABASE_URL=https://$API_DOMAIN
SUPABASE_PUBLISHABLE_KEY=$ANON_KEY
VITE_SUPABASE_PUBLISHABLE_KEY=$ANON_KEY
SUPABASE_SERVICE_ROLE_KEY=$SERVICE_ROLE_KEY
SERVICE_ROLE_KEY=$SERVICE_ROLE_KEY
EOF
chmod 600 "$ENV_FILE"
ok "Konfiguration liegt in $ENV_FILE"

# -------------------------------------------------------------- portal-bau ---
log "5/7  Portal bauen (dauert ein paar Minuten)"
cd "$REPO_DIR"
bun install
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a
export NODE_OPTIONS="--max-old-space-size=4096"
if ! bun run build; then
  echo "Der Bau ist fehlgeschlagen. Bitte die letzten Zeilen oben prüfen." >&2
  exit 1
fi

built_ok=0
for out in .output/public dist/client; do
  if [ -d "$out" ] && grep -rqF "https://$API_DOMAIN" "$out" 2>/dev/null; then
    built_ok=1
  fi
done
[ "$built_ok" -eq 1 ] || {
  echo "Der Bau enthaelt die Backend-Adresse https://$API_DOMAIN nicht." >&2
  exit 1
}
ok "Portal gebaut und mit dem Backend verbunden"

# ------------------------------------------------------------------ dienst ---
log "6/7  Portal-Dienst einrichten"
cat > "/etc/systemd/system/$SERVICE" <<EOF
[Unit]
Description=Portal (2. Instanz)
After=network-online.target

[Service]
Type=simple
WorkingDirectory=$REPO_DIR
EnvironmentFile=$ENV_FILE
Environment=PORT=$APP_PORT
Environment=HOST=127.0.0.1
ExecStart=$(command -v bun) scripts/serve.mjs
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now "$SERVICE"
sleep 3
systemctl is-active --quiet "$SERVICE" || {
  echo "Der Portal-Dienst laeuft nicht. Ausgabe:" >&2
  journalctl -u "$SERVICE" --no-pager -n 30 >&2
  exit 1
}
ok "Portal-Dienst laeuft auf Port $APP_PORT (nur lokal erreichbar)"

# ------------------------------------------------------------ web + https ---
log "7/7  Webserver, HTTPS und Firewall"
mkdir -p "$ACME_ROOT"
chmod 755 "$ACME_ROOT"
echo 'server_names_hash_bucket_size 128;' > /etc/nginx/conf.d/00-server-names-hash.conf

# Domain-Liste anlegen: Admin-Domain zuerst, Firmen-Domains spaeter ergaenzen.
touch "$DOMAINS_FILE"
chmod 640 "$DOMAINS_FILE"
if ! grep -qxF "$PORTAL_DOMAIN" "$DOMAINS_FILE"; then
  printf '%s\n' "$PORTAL_DOMAIN" >> "$DOMAINS_FILE"
fi
# Wildcard-Eintrag der alten Instanz niemals mit verwenden.
sed -i '/^[[:space:]]*\*/d' "$DOMAINS_FILE" || true

if [ -f "/etc/letsencrypt/live/$PORTAL_DOMAIN/fullchain.pem" ]; then
  ok "Zertifikat fuer $PORTAL_DOMAIN ist bereits da"
else
  echo "  · Zertifikat fuer $PORTAL_DOMAIN wird angefordert ..."
  if ! certbot certonly --webroot -w "$ACME_ROOT" -d "$PORTAL_DOMAIN" \
      --non-interactive --agree-tos -m "$ADMIN_EMAIL" --keep-until-expiring; then
    echo "  ! Zertifikat konnte nicht ausgestellt werden." >&2
    echo "    Pruefen: A-Record von $PORTAL_DOMAIN auf diese Server-IP?" >&2
    echo "    Cloudflare-Eintrag auf 'DNS only' (graue Wolke)?" >&2
    exit 1
  fi
  ok "Zertifikat fuer $PORTAL_DOMAIN ausgestellt"
fi
# Die Pruefdateien muessen fuer den Webserver lesbar bleiben.
chmod -R a+rX "$ACME_ROOT"

DOMAINS_FILE="$DOMAINS_FILE" APP_PORT="$APP_PORT" ACME_ROOT="$ACME_ROOT" \
  bash "$REPO_DIR/scripts/render-portal-nginx.sh"

# Firewall: nur SSH, HTTP und HTTPS von aussen.
if command -v ufw >/dev/null; then
  ufw allow OpenSSH >/dev/null 2>&1 || true
  ufw allow 80/tcp >/dev/null 2>&1 || true
  ufw allow 443/tcp >/dev/null 2>&1 || true
  ufw --force enable >/dev/null 2>&1 || true
  ok "Firewall aktiv (ufw)"
elif command -v firewall-cmd >/dev/null; then
  firewall-cmd --permanent --add-service=ssh >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-service=http >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-service=https >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
  ok "Firewall aktiv (firewalld)"
fi

# ------------------------------------------------------------- abschluss ----
code="$(curl -sk -o /dev/null -w '%{http_code}' "https://$PORTAL_DOMAIN/login" || echo 000)"
if [ "$code" = "200" ]; then
  ok "Portal erreichbar: https://$PORTAL_DOMAIN"
else
  warn "https://$PORTAL_DOMAIN/login antwortet mit HTTP $code – bitte gleich pruefen:"
  echo "    systemctl status $SERVICE --no-pager"
  echo "    journalctl -u $SERVICE --no-pager -n 30"
fi

cat <<EOF

Fertig. Naechste Schritte:
  • Firmen-Domain ergaenzen:  bash scripts/add-portal-domain.sh portal.firmaxy.de
  • Cloudflare danach auf 'Proxied' (orange Wolke) stellen,
    SSL/TLS-Modus auf 'Full (strict)'.
  • Backend kennt die neue Adresse noch nicht. Auf Server 2 einmal:
      cd /opt/apps/portal
      API_DOMAIN=$API_DOMAIN ADMIN_EMAIL=$ADMIN_EMAIL PORTAL_DOMAIN=$PORTAL_DOMAIN \
        bash scripts/setup-backend-server.sh
EOF
