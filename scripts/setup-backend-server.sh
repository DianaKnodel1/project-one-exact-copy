#!/usr/bin/env bash
# =============================================================================
# setup-backend-server.sh — Frisches Backend der 2. Instanz auf Server 2
#
# Installiert ausschließlich das selbst gehostete Backend:
# Datenbank, Logins, Dateien und Edge Functions. Kein Portal, kein WebID.
# Es werden keine Daten, Benutzer oder Schlüssel aus Instanz 1 übernommen.
#
# Auf Server 2 (Ubuntu 24.04) als root aus dem Projektverzeichnis ausführen:
#   API_DOMAIN=api.example.de ADMIN_EMAIL=admin@example.de \
#     bash scripts/setup-backend-server.sh
#
# Optional: PORTAL_DOMAIN=portal.example.de für spätere Login-Weiterleitungen.
# Das Skript ist wiederholbar. Automatische Aufgaben bleiben vollständig aus.
# =============================================================================
set -euo pipefail
umask 077

: "${API_DOMAIN:?API_DOMAIN fehlt (z. B. api.example.de)}"
: "${ADMIN_EMAIL:?ADMIN_EMAIL fehlt (fuer HTTPS-Zertifikate)}"
[[ "$API_DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] || {
  echo "API_DOMAIN enthaelt ungueltige Zeichen." >&2
  exit 1
}
[[ "$ADMIN_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || {
  echo "ADMIN_EMAIL ist keine gueltige E-Mail-Adresse." >&2
  exit 1
}

if [ "$(id -u)" -ne 0 ]; then
  echo "Bitte als root ausfuehren." >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SUPABASE_DIR="${SUPABASE_DIR:-/opt/supabase}"
SECRETS_FILE="$SUPABASE_DIR/.instance-secrets"
STATE_FILE="$SUPABASE_DIR/.migrations-applied"
SCHEMA_DIR="$REPO_DIR/drizzle/migrations"
PORTAL_DOMAIN="${PORTAL_DOMAIN:-}"

[ -f "$SCHEMA_DIR/0001_instance_schema_00.sql" ] || {
  echo "Schema fehlt: $SCHEMA_DIR/0001_instance_schema_00.sql" >&2
  exit 1
}
[ -f "$SCHEMA_DIR/0004_instance_schema_01.sql" ] || {
  echo "Schema fehlt: $SCHEMA_DIR/0004_instance_schema_01.sql" >&2
  exit 1
}
[ -d "$REPO_DIR/supabase/functions" ] || {
  echo "Edge Functions fehlen: $REPO_DIR/supabase/functions" >&2
  exit 1
}

log()  { printf "\n\033[1;36m▸ %s\033[0m\n" "$*"; }
ok()   { printf "\033[1;32m  ✓ %s\033[0m\n" "$*"; }
warn() { printf "\033[1;33m  ! %s\033[0m\n" "$*"; }

# Ein vorhandenes fremdes Backend niemals als „frische Instanz" überschreiben.
if [ -f "$SUPABASE_DIR/docker-compose.yml" ] && [ ! -f "$SECRETS_FILE" ]; then
  echo "$SUPABASE_DIR enthaelt bereits ein Backend ohne Instanzkennzeichnung." >&2
  echo "Aus Sicherheitsgruenden wird es nicht veraendert." >&2
  exit 1
fi

log "1/7  Systempakete fuer Ubuntu/Debian oder AlmaLinux/Rocky"
if command -v apt-get >/dev/null; then
  PM=apt
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq git curl unzip openssl ca-certificates nginx \
    certbot python3-certbot-nginx ufw python3
elif command -v dnf >/dev/null; then
  PM=dnf
  dnf install -y -q epel-release || true
  dnf install -y -q git curl unzip openssl ca-certificates nginx \
    certbot python3-certbot-nginx firewalld python3 tar
  setsebool -P httpd_can_network_connect 1 2>/dev/null || true
else
  echo "Weder apt noch dnf gefunden." >&2
  exit 1
fi
if ! command -v docker >/dev/null; then
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker
docker compose version >/dev/null
ok "Docker und Systempakete bereit ($PM)"

log "2/7  Offiziellen Backend-Stack vorbereiten"
if [ ! -f "$SUPABASE_DIR/docker-compose.yml" ]; then
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  git clone --depth 1 https://github.com/supabase/supabase "$tmp/supabase"
  mkdir -p "$SUPABASE_DIR"
  cp -a "$tmp/supabase/docker/." "$SUPABASE_DIR/"
  cp "$SUPABASE_DIR/.env.example" "$SUPABASE_DIR/.env"
  rm -rf "$tmp"
  trap - EXIT
fi

# Datenbank und API nur lokal bereitstellen; oeffentlich ist ausschliesslich nginx.
# POSTGRES_PORT bleibt numerisch, weil Container-interne Datenbank-URLs ihn nutzen.
# Die Dollarzeichen sind bewusst literal und muessen auf dem Server erhalten bleiben.
# shellcheck disable=SC2016
sed -i -E \
  -e 's#^[[:space:]]*-[[:space:]]+\$\{POSTGRES_PORT\}:5432[[:space:]]*$#      - 127.0.0.1:${POSTGRES_PORT}:5432#' \
  -e 's#^[[:space:]]*-[[:space:]]+\$\{POOLER_PROXY_PORT_TRANSACTION\}:6543[[:space:]]*$#      - 127.0.0.1:${POOLER_PROXY_PORT_TRANSACTION}:6543#' \
  "$SUPABASE_DIR/docker-compose.yml"
grep -Eq '127\.0\.0\.1:\$\{POSTGRES_PORT\}:5432' "$SUPABASE_DIR/docker-compose.yml" || {
  echo "Datenbankport konnte nicht auf localhost beschraenkt werden." >&2
  exit 1
}
grep -Eq '127\.0\.0\.1:\$\{POOLER_PROXY_PORT_TRANSACTION\}:6543' "$SUPABASE_DIR/docker-compose.yml" || {
  echo "Pooler-Port konnte nicht auf localhost beschraenkt werden." >&2
  exit 1
}
mkdir -p "$SUPABASE_DIR/volumes/functions"
cp -a "$REPO_DIR/supabase/functions/." "$SUPABASE_DIR/volumes/functions/"
# Container lesen die Init-Skripte als eigener Benutzer; ein strenger umask macht sie sonst unlesbar.
chmod -R a+rX "$SUPABASE_DIR/volumes"
ok "Backend-Dateien und Edge Functions bereit"

log "3/7  Neue Instanzschluessel erzeugen oder vorhandene wiederverwenden"
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
make_jwt() {
  local role="$1" secret="$2" header payload now exp signature
  now="$(date +%s)"
  exp=$((now + 10*365*24*3600))
  header="$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)"
  payload="$(printf '{"role":"%s","iss":"supabase","iat":%d,"exp":%d}' \
    "$role" "$now" "$exp" | b64url)"
  signature="$(printf '%s.%s' "$header" "$payload" | \
    openssl dgst -sha256 -hmac "$secret" -binary | b64url)"
  printf '%s.%s.%s' "$header" "$payload" "$signature"
}
rnd() { openssl rand -hex "$1"; }

if [ ! -f "$SECRETS_FILE" ]; then
  JWT_SECRET="$(rnd 32)"
  cat > "$SECRETS_FILE" <<EOF
POSTGRES_PASSWORD=$(rnd 24)
JWT_SECRET=$JWT_SECRET
ANON_KEY=$(make_jwt anon "$JWT_SECRET")
SERVICE_ROLE_KEY=$(make_jwt service_role "$JWT_SECRET")
DASHBOARD_PASSWORD=$(rnd 16)
SECRET_KEY_BASE=$(rnd 32)
VAULT_ENC_KEY=$(rnd 16)
PG_META_CRYPTO_KEY=$(rnd 16)
LOGFLARE_PUBLIC_ACCESS_TOKEN=$(rnd 24)
LOGFLARE_PRIVATE_ACCESS_TOKEN=$(rnd 24)
EOF
  chmod 600 "$SECRETS_FILE"
  ok "Neue Schluessel erzeugt: $SECRETS_FILE"
else
  chmod 600 "$SECRETS_FILE"
  ok "Vorhandene Instanzschluessel bleiben unveraendert"
fi
# shellcheck disable=SC1090
. "$SECRETS_FILE"

setenv() {
  if grep -q "^$1=" "$SUPABASE_DIR/.env"; then
    sed -i "s|^$1=.*|$1=$2|" "$SUPABASE_DIR/.env"
  else
    printf '%s=%s\n' "$1" "$2" >> "$SUPABASE_DIR/.env"
  fi
}
for key in POSTGRES_PASSWORD JWT_SECRET ANON_KEY SERVICE_ROLE_KEY \
  DASHBOARD_PASSWORD SECRET_KEY_BASE VAULT_ENC_KEY PG_META_CRYPTO_KEY \
  LOGFLARE_PUBLIC_ACCESS_TOKEN LOGFLARE_PRIVATE_ACCESS_TOKEN; do
  setenv "$key" "${!key}"
done
setenv DASHBOARD_USERNAME admin
setenv API_EXTERNAL_URL "https://$API_DOMAIN"
setenv SUPABASE_PUBLIC_URL "https://$API_DOMAIN"
setenv KONG_HTTP_PORT "127.0.0.1:8000"
setenv KONG_HTTPS_PORT "127.0.0.1:8443"
setenv ENABLE_EMAIL_AUTOCONFIRM false
setenv DISABLE_SIGNUP false
if [ -n "$PORTAL_DOMAIN" ]; then
  setenv SITE_URL "https://$PORTAL_DOMAIN"
  setenv ADDITIONAL_REDIRECT_URLS "https://$PORTAL_DOMAIN/**"
else
  setenv SITE_URL "https://$API_DOMAIN"
  setenv ADDITIONAL_REDIRECT_URLS "https://$API_DOMAIN/**"
fi
chmod 600 "$SUPABASE_DIR/.env"

log "4/7  Backend-Container starten"
(
  cd "$SUPABASE_DIR"
  docker compose pull -q
  docker compose up -d
)
for _ in $(seq 1 60); do
  if docker exec supabase-db pg_isready -U postgres >/dev/null 2>&1; then
    break
  fi
  sleep 3
done
docker exec supabase-db pg_isready -U postgres >/dev/null
ok "Datenbank und Backend-Dienste laufen"

log "5/7  Leeres Datenbankgeruest einspielen"
touch "$STATE_FILE"
chmod 600 "$STATE_FILE"
for file in \
  "$SCHEMA_DIR/0000_init_check.sql" \
  "$SCHEMA_DIR/0001_instance_schema_00.sql" \
  "$SCHEMA_DIR/0002_apply_schema_part1.sql" \
  "$SCHEMA_DIR/0003_add_role_values.sql" \
  "$SCHEMA_DIR/0004_instance_schema_01.sql" \
  "$SCHEMA_DIR/0005_apply_schema_rest.sql"; do
  name="$(basename "$file")"
  if grep -qxF "$name" "$STATE_FILE"; then
    ok "$name bereits angewendet"
    continue
  fi
  # Kein Transaktionsblock: PostgreSQL erlaubt ALTER TYPE ... ADD VALUE darin nicht.
  docker exec -i supabase-db psql -U supabase_admin -d postgres \
    -v ON_ERROR_STOP=1 -c 'SET check_function_bodies = false;' \
    -f - < "$file" >/dev/null
  printf '%s\n' "$name" >> "$STATE_FILE"
  ok "$name"
done

# Alle automatischen Aufgaben der frischen Instanz ausgeschaltet lassen.
# Sie werden erst mit den neuen Domains und neuen Zugangsschluesseln eingerichtet.
docker exec -i supabase-db psql -U supabase_admin -d postgres -v ON_ERROR_STOP=1 <<'SQL' >/dev/null
DO $$
DECLARE
  job_record record;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    FOR job_record IN SELECT jobid FROM cron.job LOOP
      PERFORM cron.unschedule(job_record.jobid);
    END LOOP;
  END IF;
END
$$;

INSERT INTO storage.buckets (id, name, public)
VALUES
  ('documents', 'documents', false),
  ('employee-documents', 'employee-documents', false),
  ('kyc-documents', 'kyc-documents', false),
  ('signatures', 'signatures', false),
  ('task-submissions', 'task-submissions', false),
  ('chat-attachments', 'chat-attachments', false),
  ('mail-attachments', 'mail-attachments', false),
  ('task-images', 'task-images', true),
  ('team-leader-avatars', 'team-leader-avatars', true),
  ('landing-assets', 'landing-assets', true),
  ('recruiter-avatars', 'recruiter-avatars', true),
  ('landing-media', 'landing-media', true)
ON CONFLICT (id) DO UPDATE SET public = EXCLUDED.public;
SQL

docker exec supabase-db psql -U supabase_admin -d postgres \
  -c "NOTIFY pgrst, 'reload schema';" >/dev/null
docker restart supabase-rest supabase-edge-functions >/dev/null 2>&1 || true

TABLES="$(docker exec supabase-db psql -U supabase_admin -d postgres -tAc \
  "SELECT count(*) FROM pg_tables WHERE schemaname = 'public';" | tr -d '[:space:]')"
USERS="$(docker exec supabase-db psql -U supabase_admin -d postgres -tAc \
  'SELECT count(*) FROM auth.users;' | tr -d '[:space:]')"
APPLICATIONS="$(docker exec supabase-db psql -U supabase_admin -d postgres -tAc \
  'SELECT count(*) FROM public.applications;' | tr -d '[:space:]')"
CRON_JOBS="$(docker exec supabase-db psql -U supabase_admin -d postgres -tAc \
  "SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN (SELECT count(*) FROM cron.job) ELSE 0 END;" | tr -d '[:space:]')"
[ "$TABLES" -ge 76 ] || { echo "Nur $TABLES Tabellen gefunden, mindestens 76 erwartet." >&2; exit 1; }
[ "$USERS" = "0" ] || { echo "Die frische Instanz enthaelt unerwartet $USERS Benutzer." >&2; exit 1; }
[ "$APPLICATIONS" = "0" ] || { echo "Die frische Instanz enthaelt unerwartet $APPLICATIONS Bewerbungen." >&2; exit 1; }
[ "$CRON_JOBS" = "0" ] || { echo "Es sind noch $CRON_JOBS automatische Aufgaben aktiv." >&2; exit 1; }
ok "$TABLES Tabellen, 0 Benutzer, 0 Bewerbungen, 0 automatische Aufgaben"

log "6/7  nginx, HTTPS und Firewall"
# Lange Domainnamen brauchen mehr Platz als die nginx-Voreinstellung (32).
printf 'server_names_hash_bucket_size 128;\n' > /etc/nginx/conf.d/00-server-names-hash.conf
cat > /etc/nginx/conf.d/backend-instance-2.conf <<EOF
server {
  listen 80;
  listen [::]:80;
  server_name $API_DOMAIN;
  client_max_body_size 50M;

  location / {
    proxy_pass http://127.0.0.1:8000;
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 300s;
  }
}
EOF
nginx -t
systemctl enable --now nginx
systemctl reload nginx
if certbot --nginx --non-interactive --agree-tos -m "$ADMIN_EMAIL" --redirect \
  -d "$API_DOMAIN"; then
  ok "HTTPS fuer $API_DOMAIN aktiv"
else
  warn "HTTPS noch nicht aktiv. DNS fuer $API_DOMAIN auf 190.97.165.82 pruefen und Skript erneut starten."
fi

if [ "$PM" = apt ]; then
  ufw allow OpenSSH >/dev/null
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw --force enable >/dev/null
else
  systemctl enable --now firewalld
  firewall-cmd -q --permanent --add-service=ssh --add-service=http --add-service=https
  firewall-cmd -q --reload
fi
ok "Nur SSH, HTTP und HTTPS oeffentlich"

log "7/7  Gesundheitspruefung"
CODE="$(curl -sS -o /dev/null -w '%{http_code}' \
  -H "apikey: $ANON_KEY" http://127.0.0.1:8000/auth/v1/health || true)"
[ "$CODE" != "000" ] && [ "$CODE" -lt 500 ] || {
  echo "Backend-Gesundheitspruefung fehlgeschlagen (HTTP $CODE)." >&2
  exit 1
}
ok "Login-Dienst antwortet lokal (HTTP $CODE)"

cat <<EOF

Backend-Grundinstallation abgeschlossen.
  Oeffentliche Adresse: https://$API_DOMAIN
  Gesundheitspruefung:  https://$API_DOMAIN/auth/v1/health
  Schluesseldatei:      $SECRETS_FILE
  Dateirechte:          nur root; Werte nicht in den Chat kopieren

Wichtig:
  - Die Schluesseldatei jetzt sicher in einem Passwortmanager ablegen.
  - Die oeffentlichen und privaten Schluessel werden erst beim Frontend-Setup
    auf Server 1 benoetigt.
  - Automatische Aufgaben sind weiterhin vollstaendig deaktiviert.
EOF
