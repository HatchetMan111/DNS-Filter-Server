#!/usr/bin/env bash
# FilterDNS – inneres Installationsskript, läuft im LXC (Debian 12, root).
# Versions-Marker: FILTERDNS-INNER-VERSION 1
#
# Erwartet den entpackten Upstream-Quellcode in /root/filterdns-src
# (wird vom äußeren Skript per pct push übertragen).
# Bestehende Konfiguration in /etc/filterdns/filterdns.env wird beim
# Update erhalten; nur explizit übergebene Werte überschreiben sie.
set -Eeuo pipefail

APP_DIR="${APP_DIR:-/opt/filterdns}"
APP_USER="${APP_USER:-filterdns}"
DATA_DIR="${DATA_DIR:-/var/lib/filterdns/blocklists}"
ENV_FILE="/etc/filterdns/filterdns.env"
ADMIN_TXT="/root/filterdns-admin.txt"
SRC_DIR="/root/filterdns-src"
APP_PORT="${APP_PORT:-8080}"
TZ_NAME="${TZ:-Europe/Berlin}"

# Vom Host übergebene Werte (leer = bestehend/Default)
IN_DOMAIN="${FILTERDNS_DOMAIN:-}"
IN_UPSTREAM="${FILTERDNS_UPSTREAM_DNS:-}"
IN_ADMIN_PASSWORD="${FILTERDNS_ADMIN_PASSWORD:-}"
IN_PUBLIC_URL="${FILTERDNS_PUBLIC_URL:-}"

# pct exec liefert ein PATH ohne /usr/local/bin – Node liegt dort per
# Symlink, also voranstellen (Live-Lauf CT 112: "node: command not found").
export PATH="/usr/local/bin:$PATH"

msg_info() { echo -e " \033[34mℹ\033[0m $*"; }
msg_ok()   { echo -e " \033[32m✓\033[0m $*"; }
msg_warn() { echo -e " \033[33m⚠\033[0m $*"; }
msg_error(){ echo -e " \033[31m✗\033[0m $*" >&2; }
die()      { msg_error "$*"; exit 1; }

on_error() {
  local rc=$1 line=$2
  msg_error "Fehler im Inner-Skript (Exit $rc, Zeile $line): $BASH_COMMAND"
  exit "$rc"
}
trap 'on_error $? $LINENO' ERR

[ "$EUID" -eq 0 ] || die "Inner-Skript muss als root laufen"

# Fallback: Tarball vom Host noch nicht entpackt (äußeres Skript entpackt
# normalerweise selbst) → hier nachholen, statt mit fehlenden Quellen abzubrechen.
if [ ! -f "$SRC_DIR/filterdns/__main__.py" ] && [ -f /root/filterdns-src.tar.gz ]; then
  msg_info "Entpacke Quell-Tarball nach $SRC_DIR"
  mkdir -p "$SRC_DIR"
  tar -xzf /root/filterdns-src.tar.gz -C "$SRC_DIR"
fi

[ -f "$SRC_DIR/filterdns/__main__.py" ] || die "Upstream-Quellen fehlen in $SRC_DIR – äußeres Skript erneut ausführen"
[ -f "$SRC_DIR/web/package.json" ] || die "Upstream-web/ fehlt in $SRC_DIR"

# ── Wiederverwendbare Werte aus bestehender Env-Datei (Update-Pfad) ─────────
env_get() {
  # $1 = Key, $2 = Datei → Wert ohne umgebende Quotes (letzte Zuweisung gewinnt)
  local v=""
  [ -f "$2" ] || { echo ""; return; }
  v="$(grep -E "^$1=" "$2" 2>/dev/null | tail -1 | cut -d= -f2- || true)"
  v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
  echo "$v"
}

EXIST_DOMAIN="$(env_get FILTERDNS_DOMAIN "$ENV_FILE")"
EXIST_UPSTREAM_RAW="$(env_get FILTERDNS_UPSTREAM_DNS "$ENV_FILE")"
EXIST_ADMIN_PASSWORD="$(env_get FILTERDNS_ADMIN_PASSWORD "$ENV_FILE")"
EXIST_PUBLIC_URL="$(env_get FILTERDNS_PUBLIC_URL "$ENV_FILE")"
EXIST_DB_URL="$(env_get DATABASE_URL "$ENV_FILE")"
EXIST_SECRET="$(env_get SECRET_KEY "$ENV_FILE")"

DOMAIN="${IN_DOMAIN:-${EXIST_DOMAIN:-filterdns.lan}}"
UPSTREAM_IN="${IN_UPSTREAM:-}"
ADMIN_PASSWORD="${IN_ADMIN_PASSWORD:-$EXIST_ADMIN_PASSWORD}"
PUBLIC_URL="${IN_PUBLIC_URL:-$EXIST_PUBLIC_URL}"

# Upstream-Liste: Komma-Form ("1.1.1.1,8.8.8.8") oder JSON-Form akzeptieren,
# in der Env-Datei als JSON speichern (pydantic-settings-Listenformat).
normalize_upstream() {
  local raw="$1"
  [ -z "$raw" ] && raw="1.1.1.1,8.8.8.8"
  case "$raw" in
    \[*) echo "$raw" ;;
    *) python3 -c 'import json,sys; print(json.dumps([x.strip() for x in sys.argv[1] if x.strip()]))' "$(echo "$raw" | tr ',' ' ')" ;;
  esac
}
if [ -n "$UPSTREAM_IN" ]; then
  UPSTREAM_JSON="$(normalize_upstream "$UPSTREAM_IN")"
elif [ -n "$EXIST_UPSTREAM_RAW" ]; then
  UPSTREAM_JSON="$(normalize_upstream "$EXIST_UPSTREAM_RAW")"
else
  UPSTREAM_JSON="$(normalize_upstream "")"
fi
FIRST_UPSTREAM="$(echo "$UPSTREAM_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0])' 2>/dev/null || echo 1.1.1.1)"

# Validierung (Werte landen unquoted in der systemd-Env-Datei)
[[ "$DOMAIN" =~ ^[A-Za-z0-9._-]+$ ]] || die "Ungültige Domain: $DOMAIN"
if [ -n "$ADMIN_PASSWORD" ]; then
  [[ "$ADMIN_PASSWORD" =~ ^[A-Za-z0-9_@#%+=:,.~-]+$ ]] || die "Admin-Passwort enthält nicht unterstützte Zeichen (Leer-/Sonderzeichen wie \$ ' \" \\ vermeiden)"
  [ "${#ADMIN_PASSWORD}" -ge 8 ] || die "Admin-Passwort zu kurz (mind. 8 Zeichen)"
fi

ADMIN_GENERATED=0
if [ -z "$ADMIN_PASSWORD" ]; then
  ADMIN_PASSWORD="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
  ADMIN_GENERATED=1
fi

if [ -n "$EXIST_DB_URL" ]; then
  DB_PASSWORD="$(echo "$EXIST_DB_URL" | sed -E 's#.*://filterdns:([^@]+)@.*#\1#')"
else
  DB_PASSWORD="$(openssl rand -hex 24)"
fi
SECRET_KEY_VAL="${EXIST_SECRET:-$(openssl rand -hex 32)}"

msg_info "Stelle sicher, dass DNS funktioniert"
for _ in 1 2 3; do
  if getent hosts deb.debian.org >/dev/null 2>&1; then break; fi
  sleep 2
done

# ── Pakete ──────────────────────────────────────────────────────────────────
msg_info "Installiere Pakete (Python 3.11, PostgreSQL, Build-Tools)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  ca-certificates curl git gnupg jq openssl xz-utils \
  python3 python3-venv python3-pip \
  postgresql postgresql-contrib \
  build-essential libpq-dev \
  dnsutils >/dev/null

# ── Node 20 (Debian 12 liefert nur Node 18; Upstream-Dockerfile nutzt 20) ──
install_node20() {
  local larch ver url dest
  case "$(dpkg --print-architecture)" in
    amd64) larch=x64 ;;
    arm64) larch=arm64 ;;
    *) die "Unbekannte Architektur für Node-Download: $(dpkg --print-architecture)" ;;
  esac
  ver="$(curl -fsSL https://nodejs.org/dist/index.json \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(next(x["version"] for x in d if x["version"].startswith("v20.") and x.get("lts")))' 2>/dev/null || true)"
  [ -n "$ver" ] || ver="v20.19.5"
  url="https://nodejs.org/dist/${ver}/node-${ver}-linux-${larch}.tar.xz"
  dest="/usr/local/lib/node-${ver}"
  msg_info "Installiere Node ${ver} (${larch})"
  if [ ! -x "$dest/bin/node" ]; then
    mkdir -p "$dest"
    curl -fsSL "$url" | tar -xJ -C "$dest" --strip-components=1
  fi
  ln -sf "$dest/bin/node" /usr/local/bin/node
  ln -sf "$dest/bin/npm" /usr/local/bin/npm
  ln -sf "$dest/bin/npx" /usr/local/bin/npx
  ln -sf "$dest/bin/corepack" /usr/local/bin/corepack 2>/dev/null || true
  hash -r 2>/dev/null || true
  "$dest/bin/node" --version >/dev/null 2>&1 || die "Node-Binary nach Installation nicht ausführbar: $dest/bin/node"
}
if command -v node >/dev/null 2>&1; then
  NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
else
  NODE_MAJOR=0
fi
if [ "${NODE_MAJOR:-0}" -lt 20 ] 2>/dev/null; then
  install_node20
fi
msg_ok "Node $(node --version) / npm $(npm --version)"

# ── Nutzer + Verzeichnisse ──────────────────────────────────────────────────
msg_info "Lege Nutzer $APP_USER an"
if ! id "$APP_USER" >/dev/null 2>&1; then
  useradd --system --create-home --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$APP_USER"
fi
mkdir -p "$APP_DIR" "$DATA_DIR" /etc/filterdns
chown -R "$APP_USER:$APP_USER" "$DATA_DIR" 2>/dev/null || true

# systemd-resolved-Stub (127.0.0.53:53) abschalten, sonst kollidiert
# FilterDNS' Bind auf 0.0.0.0:53.
if systemctl is-active systemd-resolved >/dev/null 2>&1; then
  msg_info "Schalte systemd-resolved-Stub-Listener ab (Port 53 für FilterDNS)"
  mkdir -p /etc/systemd/resolved.conf.d
  printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/10-filterdns.conf
  systemctl restart systemd-resolved >/dev/null 2>&1 || true
  # Zeigt /etc/resolv.conf noch auf den Stub (127.0.0.53), einen eigenen
  # Nameserver setzen, damit der Container selbst erreichbar bleibt.
  if grep -q "127.0.0.53" /etc/resolv.conf 2>/dev/null; then
    ( rm -f /etc/resolv.conf && printf 'nameserver %s\n' "$FIRST_UPSTREAM" > /etc/resolv.conf ) 2>/dev/null || true
  fi
fi

# ── App-Dateien ─────────────────────────────────────────────────────────────
msg_info "App-Dateien nach $APP_DIR"
# .venv und data/ des Ziels nicht mit dem (leeren) Quellstand überschreiben
cp -a "$SRC_DIR"/. "$APP_DIR"/
mkdir -p "$APP_DIR/data" "$DATA_DIR"

# ── Frontend bauen (SvelteKit) ──────────────────────────────────────────────
# Upstream-Bug an HEAD: web/src/lib/stores.ts fehlt im Repo (die globale
# .gitignore-Regel "lib/" hat sie verschluckt) → Build schlägt ohne sie fehl.
# Nur anlegen, wenn sie fehlt; sobald upstream sie mitliefert, greift die echte.
if [ ! -f "$APP_DIR/web/src/lib/stores.ts" ]; then
  msg_warn "Upstream fehlt web/src/lib/stores.ts – lege kompatiblen Shim an (wird entfernt, sobald upstream repariert)"
  cat > "$APP_DIR/web/src/lib/stores.ts" <<'EOF'
import { writable } from 'svelte/store';

export interface Toast {
	id: number;
	type: 'success' | 'error' | 'info';
	message: string;
}

function createToasts() {
	const { subscribe, update } = writable<Toast[]>([]);
	let nextId = 0;
	const push = (type: Toast['type'], message: string) => {
		const id = ++nextId;
		update((t) => [...t, { id, type, message }]);
		setTimeout(() => update((t) => t.filter((x) => x.id !== id)), 4000);
	};
	return {
		subscribe,
		success: (m: string) => push('success', m),
		error: (m: string) => push('error', m),
		info: (m: string) => push('info', m)
	};
}

export const toasts = createToasts();
export const isAdmin = writable<boolean>(false);
EOF
fi

msg_info "Baue Web-Oberfläche (SvelteKit, Node 20)"
cd "$APP_DIR/web"
npm ci --silent >/dev/null 2>&1 || npm install --silent >/dev/null
npm run build --silent >/dev/null
test -f "$APP_DIR/web/build/index.html" || die "Frontend-Build ohne build/index.html fehlgeschlagen"
rm -rf "$APP_DIR/filterdns/static"
mkdir -p "$APP_DIR/filterdns/static"
cp -a "$APP_DIR/web/build"/. "$APP_DIR/filterdns/static"/
cd "$APP_DIR"
msg_ok "Frontend gebaut"

# ── Python-Umgebung (Poetry wie im Upstream-Dockerfile) ────────────────────
msg_info "Python-Umgebung (venv + Poetry, kann dauern)"
if [ ! -x "$APP_DIR/.venv/bin/python" ]; then
  python3 -m venv "$APP_DIR/.venv"
fi
"$APP_DIR/.venv/bin/pip" install --quiet --upgrade pip >/dev/null
"$APP_DIR/.venv/bin/pip" install --quiet "poetry==1.7.1" >/dev/null
export VIRTUAL_ENV="$APP_DIR/.venv"
export PATH="$APP_DIR/.venv/bin:$PATH"
"$APP_DIR/.venv/bin/poetry" config virtualenvs.create false >/dev/null 2>&1 || true
"$APP_DIR/.venv/bin/poetry" install --no-dev --no-interaction >/dev/null
msg_ok "Python-Abhängigkeiten installiert"

# ── PostgreSQL ──────────────────────────────────────────────────────────────
msg_info "PostgreSQL starten + Datenbank einrichten"
systemctl start postgresql >/dev/null 2>&1 || \
  (pg_ctlcluster "$(pg_lsclusters --no-header 2>/dev/null | awk 'NR==1{print $1" "$2}')" start >/dev/null 2>&1) || \
  service postgresql start >/dev/null 2>&1 || true
for _ in $(seq 1 15); do
  pg_isready -q >/dev/null 2>&1 && break
  sleep 1
done
pg_isready >/dev/null 2>&1 || die "PostgreSQL antwortet nicht (pg_isready)"

if ! su postgres -c "psql -tAc \"SELECT 1 FROM pg_roles WHERE rolname='filterdns'\"" 2>/dev/null | grep -q 1; then
  su postgres -c "psql -v ON_ERROR_STOP=1" <<SQL
CREATE USER filterdns WITH PASSWORD '${DB_PASSWORD}';
SQL
fi
if ! su postgres -c "psql -tAc \"SELECT 1 FROM pg_database WHERE datname='filterdns'\"" 2>/dev/null | grep -q 1; then
  su postgres -c "createdb -O filterdns filterdns"
fi
msg_ok "Datenbank 'filterdns' bereit"

# ── Env-Datei ───────────────────────────────────────────────────────────────
msg_info "Konfiguration ($ENV_FILE)"
TLS_ENV_LINES=""
if [ -f /etc/filterdns/tls/cert.pem ] && [ -f /etc/filterdns/tls/key.pem ]; then
  TLS_ENV_LINES="FILTERDNS_TLS_CERT=/etc/filterdns/tls/cert.pem
FILTERDNS_TLS_KEY=/etc/filterdns/tls/key.pem"
  msg_info "TLS-Zertifikat gefunden → DoH (443) + DoT (853) werden aktiviert"
else
  msg_warn "Kein TLS-Zertifikat → nur DNS53 (53) + UI (8080). DoH/DoT später per --tls-cert/--tls-key nachrüstbar."
fi

{
  echo "DATABASE_URL=postgresql://filterdns:${DB_PASSWORD}@127.0.0.1:5432/filterdns"
  echo "FILTERDNS_DOMAIN=${DOMAIN}"
  echo "FILTERDNS_ADMIN_PORT=${APP_PORT}"
  echo "FILTERDNS_ADMIN_PASSWORD=${ADMIN_PASSWORD}"
  echo "FILTERDNS_UPSTREAM_DNS='${UPSTREAM_JSON}'"
  echo "FILTERDNS_BLOCKLIST_CACHE_DIR=${DATA_DIR}"
  echo "FILTERDNS_DEBUG=false"
  echo "SECRET_KEY=${SECRET_KEY_VAL}"
  [ -n "$PUBLIC_URL" ] && echo "FILTERDNS_PUBLIC_URL=${PUBLIC_URL}"
  [ -n "$TLS_ENV_LINES" ] && echo "$TLS_ENV_LINES"
} > "$ENV_FILE"
chmod 0640 "$ENV_FILE"
chown root:"$APP_USER" "$ENV_FILE" 2>/dev/null || chmod 0600 "$ENV_FILE"

# Admin-Zugangsdaten für den Host-Betreiber ablegen (nur root lesbar)
{
  echo "FilterDNS Admin-UI: http://<container-ip>:${APP_PORT}"
  echo "Admin-Passwort: ${ADMIN_PASSWORD}"
  echo "Domain: ${DOMAIN}"
  echo "Upstream-DNS: ${UPSTREAM_JSON}"
  echo "Konfiguration: ${ENV_FILE}"
} > "$ADMIN_TXT"
chmod 0600 "$ADMIN_TXT"

# ── DB-Migrationen ──────────────────────────────────────────────────────────
msg_info "Datenbank-Migrationen (alembic upgrade head)"
# Nur DATABASE_URL exportieren statt die ganze Env-Datei zu sourcen
# (die JSON-Liste beim Upstream würde Bash-Sourcing brechen).
# Wichtig: SQLAlchemy >= 2.1 (frische Auflösung ohne poetry.lock) nutzt als
# Default-Treiber das psycopg-v3-Modul, das upstream nicht installiert ist –
# Alembic deshalb explizit mit dem vorhandenen psycopg2-Treiber fahren.
ALEMBIC_DB_URL="$(env_get DATABASE_URL "$ENV_FILE" | sed 's|^postgresql://|postgresql+psycopg2://|')"
DATABASE_URL="${ALEMBIC_DB_URL}" "$APP_DIR/.venv/bin/alembic" upgrade head >/dev/null
msg_ok "Migrationen durch"

# ── Update-Skript im Container ──────────────────────────────────────────────
cat > /usr/local/bin/filterdns-update <<'EOS'
#!/usr/bin/env bash
# FilterDNS aktualisieren: frischen Upstream-Tarball holen und Inner-Skript
# erneut laufen lassen (Env-Datei/Datenbank bleiben erhalten).
set -Eeuo pipefail
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
curl -fsSL "https://codeload.github.com/zkmkarlsruhe/filterdns/tar.gz/refs/heads/main" -o "$TMP/up.tar.gz"
mkdir -p /root/filterdns-src
tar -xzf "$TMP/up.tar.gz" -C /root/filterdns-src --strip-components=1
if [ -x /root/filterdns-inner.sh ]; then
  bash /root/filterdns-inner.sh
else
  echo "Inner-Skript fehlt – bitte vom Proxmox-Host den Einzeiler mit --update ausführen." >&2
  exit 1
fi
EOS
chmod +x /usr/local/bin/filterdns-update

# ── systemd-Dienst ──────────────────────────────────────────────────────────
msg_info "Systemd-Dienst einrichten"
cat > /etc/systemd/system/filterdns.service <<EOF
[Unit]
Description=FilterDNS – self-hosted DNS filter (DoH/DoT/DNS53 + Web UI)
Documentation=https://github.com/zkmkarlsruhe/filterdns
After=network-online.target postgresql.service
Wants=network-online.target
Requires=postgresql.service

[Service]
Type=simple
User=${APP_USER}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${ENV_FILE}
ExecStart=${APP_DIR}/.venv/bin/python -m filterdns
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
# Ports < 1024 als Nicht-root binden (53/443/853)
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=${DATA_DIR} ${APP_DIR}/data

[Install]
WantedBy=multi-user.target
EOF

chown -R "$APP_USER:$APP_USER" "$APP_DIR" "$DATA_DIR" 2>/dev/null || true
# Blocklisten-Cache muss schreibbar sein (Env zeigt nach /var/lib/filterdns)
chown -R "$APP_USER:$APP_USER" /var/lib/filterdns 2>/dev/null || true

systemctl daemon-reload
systemctl enable filterdns.service >/dev/null 2>&1 || true
# Wichtig: restart statt enable --now (Update-Falle: --now ist No-op, wenn
# der Dienst schon läuft – alter Code bliebe im Speicher).
systemctl restart filterdns.service >/dev/null 2>&1 || true

# Zeitzone setzen
if [ -n "${TZ_NAME:-}" ]; then
  ln -snf "/usr/share/zoneinfo/$TZ_NAME" /etc/localtime 2>/dev/null || true
  echo "$TZ_NAME" > /etc/timezone 2>/dev/null || true
fi

msg_info "Warte auf Web-UI/API (erster Start lädt Blocklisten, kann Minuten dauern)"
for _ in $(seq 1 90); do
  if curl -fs -m 2 "http://127.0.0.1:${APP_PORT}/api/health" >/dev/null 2>&1; then
    msg_ok "API antwortet auf Port $APP_PORT"
    break
  fi
  sleep 2
done

if curl -fs -m 2 "http://127.0.0.1:${APP_PORT}/api/health" >/dev/null 2>&1; then
  :
else
  msg_warn "API noch nicht bereit – Blocklisten-Ladung läuft ggf. noch. Logs: journalctl -u filterdns"
fi

if dig +short +time=3 +tries=1 @127.0.0.1 example.com >/dev/null 2>&1; then
  msg_ok "DNS53-Testauflösung läuft (127.0.0.1:53)"
else
  msg_warn "DNS53-Testauflösung lokal noch nicht erfolgreich – journalctl -u filterdns prüfen"
fi

msg_ok "Installation abgeschlossen"
echo "  Admin-Passwort: $ADMIN_TXT (chmod 600)"
if [ "$ADMIN_GENERATED" -eq 1 ]; then
  echo "  Generiertes Admin-Passwort: $ADMIN_PASSWORD"
fi
