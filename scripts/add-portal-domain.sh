#!/usr/bin/env bash
# =============================================================================
# add-portal-domain.sh — neue Firmen-Domain fuer das Portal einrichten
#
# Die Domain muss bereits per A-Record auf die Frontend-Server-IP zeigen
# (vorerst "DNS only", damit das Zertifikat ausgestellt werden kann).
#
# Aufruf auf Server 1 (Frontend) als root:
#   bash scripts/add-portal-domain.sh portal.firmaxy.de
#
# Mehrere Domains in einem Durchlauf:
#   bash scripts/add-portal-domain.sh portal.a.de portal.b.de
#
# Das Skript ist wiederholbar. Bereits vorhandene Zertifikate bleiben stehen.
# =============================================================================
set -euo pipefail

DOMAINS_FILE="${DOMAINS_FILE:-/opt/apps/portal/portal-domains.txt}"
ACME_ROOT="${ACME_ROOT:-/var/www/portal-acme}"
ADMIN_EMAIL="${ADMIN_EMAIL:-}"

if [ "$(id -u)" -ne 0 ]; then
  echo "Bitte als root ausfuehren." >&2
  exit 1
fi
if [ "$#" -lt 1 ]; then
  echo "Usage: bash scripts/add-portal-domain.sh <domain> [weitere-domains ...]" >&2
  exit 1
fi
if [ -z "$ADMIN_EMAIL" ]; then
  # E-Mail aus der Backend-Konfiguration uebernehmen, falls dort hinterlegt
  if [ -f /opt/supabase/.instance-secrets ] && grep -q '^ADMIN_EMAIL=' /opt/supabase/.instance-secrets; then
    ADMIN_EMAIL="$(grep '^ADMIN_EMAIL=' /opt/supabase/.instance-secrets | tail -n1 | cut -d= -f2-)"
  fi
fi
if [ -z "$ADMIN_EMAIL" ]; then
  echo "ADMIN_EMAIL fehlt. Aufruf mit: ADMIN_EMAIL=admin@beispiel.de bash scripts/add-portal-domain.sh <domain>" >&2
  exit 1
fi

mkdir -p "$ACME_ROOT"
touch "$DOMAINS_FILE"

for raw in "$@"; do
  d="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  d="${d#https://}"; d="${d#http://}"; d="${d%%/*}"
  [[ "$d" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || {
    echo "  ! $raw ist keine gueltige Domain – uebersprungen" >&2
    continue
  }
  if ! grep -qxF "$d" "$DOMAINS_FILE"; then
    printf '%s\n' "$d" >> "$DOMAINS_FILE"
    echo "  + $d in die Domain-Liste eingetragen"
  else
    echo "  · $d ist bereits eingetragen"
  fi

  if [ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]; then
    echo "  ✓ Zertifikat fuer $d vorhanden"
    continue
  fi
  echo "  · Zertifikat fuer $d wird angefordert ..."
  if certbot certonly --webroot -w "$ACME_ROOT" -d "$d" \
      --non-interactive --agree-tos -m "$ADMIN_EMAIL" --keep-until-expiring; then
    echo "  ✓ Zertifikat fuer $d ausgestellt"
  else
    echo "  ! Zertifikat fuer $d fehlgeschlagen. Pruefen:" >&2
    echo "    1. A-Record der Domain zeigt auf die Frontend-IP?" >&2
    echo "    2. Cloudflare-Eintrag auf 'DNS only' (graue Wolke)?" >&2
  fi
done

bash "$(cd "$(dirname "$0")" && pwd)/render-portal-nginx.sh"
