#!/usr/bin/env bash
# =============================================================================
#  🛡️ FilterDNS – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/DNS-Filter-Server
#  Upstream: https://github.com/zkmkarlsruhe/filterdns
#
#  Selbst-gehosteter DNS-Filter mit Profilen (DoH/DoT/DNS53) + SvelteKit-
#  Web-UI – das AEU-DNS-Modell, aber auf deinem eigenen Proxmox-LXC.
#  NATIV installiert (Debian 12 + Python 3.11 + PostgreSQL + Node-Build),
#  KEIN Docker nötig. systemd-Dienst "filterdns", Ports 53/443/853/8080.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DNS-Filter-Server/main/install/filterdns.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --domain dns.example.com --upstream 1.1.1.1,8.8.8.8
#    ... " --tls-cert /pfad/fullchain.pem --tls-key /pfad/key.pem
#
#  Update / Status / Deinstall / Debug:
#    ... " --update | --status | --uninstall | --debug
#
#  Hinweis: FilterDNS ist jung (Upstream v0.1.0). Als Test-LXC betreiben,
#  nicht als Haus-DNS missbrauchen, bevor du es geprüft hast. Die Admin-UI
#  (8080) niemals ins Internet exponieren.
# =============================================================================

set -Eeuo pipefail

# ⚠️ PRÜFUNG: Muss AUF DEM PROXMOX-HOST laufen, nicht im Container!
if [ -f /run/systemd/container ] || [ -f /.dockerenv ] || grep -q "container=lxc" /proc/1/environ 2>/dev/null; then
    echo "✗ FEHLER: Dieser Installer muss AUF DEM PROXMOX-HOST laufen, NICHT im Container!" >&2
    echo "  Du bist gerade in einem Container (LXC/Docker)." >&2
    echo "  Führe den Installer auf dem Proxmox-Host aus:" >&2
    echo "    bash -c \"\$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DNS-Filter-Server/main/install/filterdns.sh)\"" >&2
    exit 1
fi

# ── Defaults ────────────────────────────────────────────────────────────────
APP_NAME="filterdns"
CT_HOSTNAME="filterdns"
RAW_URL="https://raw.githubusercontent.com/HatchetMan111/DNS-Filter-Server/main/install/filterdns.sh"
UPSTREAM_REPO="zkmkarlsruhe/filterdns"
ONE_LINER="bash -c \"\$(wget -qLO - ${RAW_URL})\""
APP_PORT="8080"
DEFAULT_CORES=2
DEFAULT_RAM=2048
DEFAULT_SWAP=512
DEFAULT_DISK=10

CT_ID=""
CT_STORAGE=""
CT_BRIDGE="vmbr0"
CT_IP=""
CT_TEMPLATE=""
WEB_PORT="$APP_PORT"
MODE="install"
DEBUG=0
ASSUME_YES=0

# FilterDNS-spezifisch (leer = Default/Erhalt der bestehenden Werte im CT)
FD_DOMAIN=""
FD_UPSTREAM=""
FD_ADMIN_PASSWORD=""
FD_PUBLIC_URL=""
TLS_CERT=""
TLS_KEY=""

CT_CORES="${CT_CORES:-$DEFAULT_CORES}"
CT_MEMORY="${CT_MEMORY:-$DEFAULT_RAM}"
CT_SWAP="${CT_SWAP:-$DEFAULT_SWAP}"
CT_ROOTFS="${CT_ROOTFS:-$DEFAULT_DISK}"
UNPRIVILEGED="${UNPRIVILEGED:-1}"
TZ_NAME="${TZ:-Europe/Berlin}"
LOG_FILE="/tmp/${APP_NAME}-install.log"
STAGE_DIR=""

if [ -t 1 ]; then
  C_RESET=$'\033[0m'; C_INFO=$'\033[34m'; C_OK=$'\033[32m'
  C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_BOLD=$'\033[1m'
else
  C_RESET=""; C_INFO=""; C_OK=""; C_WARN=""; C_ERR=""; C_BOLD=""
fi

msg_info() { echo "${C_INFO}ℹ${C_RESET} $*"; }
msg_ok()   { echo "${C_OK}✓${C_RESET} $*"; }
msg_warn() { echo "${C_WARN}!${C_RESET} $*"; }
msg_error(){ echo "${C_ERR}✗${C_RESET} $*" >&2; }
die()      { msg_error "$*"; exit 1; }

header() {
  local line="────────────────────────────────────────────────────────────"
  echo "${C_BOLD}${C_INFO}╭${line:0:58}╮${C_RESET}"
  echo "${C_BOLD}${C_INFO}│ 🛡️  FilterDNS – Proxmox VE Installer (nativ)        │${C_RESET}"
  echo "${C_BOLD}${C_INFO}│     Eigener DNS-Filter mit Profilen + Web-UI        │${C_RESET}"
  echo "${C_BOLD}${C_INFO}╰${line:0:58}╯${C_RESET}"
  echo
}

on_error() {
  local ec=$1 line=$2 cmd=$3 f=1
  msg_error "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
  msg_error "Fehlgeschlagener Befehl: ${cmd}"
  while (( f < ${#FUNCNAME[@]} )); do
    msg_error "  ↳ ${FUNCNAME[$f]}() @ ${BASH_SOURCE[$((f-1))]:-?}:${BASH_LINENO[$((f-1))]:-?}"
    f=$((f+1))
  done
  if [ -f "$LOG_FILE" ]; then
    msg_info "Letzte Logzeilen (${LOG_FILE}):"
    tail -n 15 "$LOG_FILE" | sed 's/^/    /' >&2 || true
  fi
  if [ -n "${CT_ID:-}" ] && pct status "$CT_ID" &>/dev/null; then
    msg_info "Container-Logs (Setup + Service):"
    pct exec "$CT_ID" -- sh -c '
        tail -n 40 /var/log/filterdns-setup.log 2>/dev/null
        echo "--- systemctl status filterdns ---"
        systemctl status filterdns --no-pager 2>/dev/null | head -n 12
        echo "--- journalctl -u filterdns ---"
        journalctl -u filterdns --no-pager 2>/dev/null | tail -n 20
    ' 2>/dev/null | sed 's/^/    /' >&2 || true
    msg_info "Container ${CT_ID} wurde NICHT gelöscht – Inspektion: pct enter ${CT_ID}"
    msg_info "Aufräumen: pct stop ${CT_ID} && pct destroy ${CT_ID} --purge"
  fi
  msg_info "Vollständiges Log: ${LOG_FILE} & Container-Log: /var/log/filterdns-setup.log"
  msg_info "Neu ausführen mit vollem bash -x-Trace:  ${ONE_LINER} --debug"
  exit "$ec"
}

usage() {
  sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

parse_args() {
  local -a args=("$@")
  if [[ "${0:0:1}" == "-" ]]; then
    args=("$0" "$@")
  fi
  if [[ "${args[0]:-}" == "--" ]]; then
    args=("${args[@]:1}")
  fi

  while [[ ${#args[@]} -gt 0 ]]; do
    case "${args[0]}" in
      --id|-ctid)   CT_ID="${args[1]}"; args=("${args[@]:2}") ;;
      --hostname)   CT_HOSTNAME="${args[1]}"; args=("${args[@]:2}") ;;
      --storage)    CT_STORAGE="${args[1]}"; args=("${args[@]:2}") ;;
      --cores)      CT_CORES="${args[1]}"; args=("${args[@]:2}") ;;
      --memory)     CT_MEMORY="${args[1]}"; args=("${args[@]:2}") ;;
      --swap)       CT_SWAP="${args[1]}"; args=("${args[@]:2}") ;;
      --rootfs)     CT_ROOTFS="${args[1]}"; args=("${args[@]:2}") ;;
      --bridge)     CT_BRIDGE="${args[1]}"; args=("${args[@]:2}") ;;
      --ip)         CT_IP="${args[1]}"; args=("${args[@]:2}") ;;
      --port)       WEB_PORT="${args[1]}"; args=("${args[@]:2}") ;;
      --domain)     FD_DOMAIN="${args[1]}"; args=("${args[@]:2}") ;;
      --upstream)   FD_UPSTREAM="${args[1]}"; args=("${args[@]:2}") ;;
      --admin-password) FD_ADMIN_PASSWORD="${args[1]}"; args=("${args[@]:2}") ;;
      --public-url) FD_PUBLIC_URL="${args[1]}"; args=("${args[@]:2}") ;;
      --tls-cert)   TLS_CERT="${args[1]}"; args=("${args[@]:2}") ;;
      --tls-key)    TLS_KEY="${args[1]}"; args=("${args[@]:2}") ;;
      --update)     MODE="update"; args=("${args[@]:1}") ;;
      --uninstall)  MODE="uninstall"; args=("${args[@]:1}") ;;
      --status)     MODE="status"; args=("${args[@]:1}") ;;
      --yes|-y)     ASSUME_YES=1; args=("${args[@]:1}") ;;
      --debug)      DEBUG=1; args=("${args[@]:1}") ;;
      --help|-h)    usage ;;
      *)            die "Unbekannte Option: ${args[0]} (--help für Hilfe)" ;;
    esac
  done

  if [ "$DEBUG" -eq 1 ]; then
    set -x
  fi

  if [ -n "$TLS_CERT" ] || [ -n "$TLS_KEY" ]; then
    [ -n "$TLS_CERT" ] && [ -f "$TLS_CERT" ] || die "--tls-cert fehlt oder Datei nicht gefunden: ${TLS_CERT:-}"
    [ -n "$TLS_KEY" ] && [ -f "$TLS_KEY" ] || die "--tls-key fehlt oder Datei nicht gefunden: ${TLS_KEY:-}"
  fi
}

trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

require_host_prereqs() {
  local missing=()
  for tool in pct pveam pvesm pvesh wget tar; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  if (( ${#missing[@]} > 0 )); then
    msg_error "Fehlende Proxmox-Werkzeuge: ${missing[*]}"
    msg_error "Dieser Installer muss AUF DEM PROXMOX-HOST als root ausgeführt werden."
    die "Installiere auf dem Proxmox-Host: ${ONE_LINER}"
  fi
  [ "$EUID" -eq 0 ] || die "Bitte als root auf dem Proxmox-Host ausführen."
}

find_ct_by_hostname() {
  # `pct list` enthält KEINEN Hostnamen (Spalte 2 = Status) – deshalb über
  # `pct config` pro Container den Hostnamen prüfen.
  local id
  for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
    if pct config "$id" 2>/dev/null | awk -F': ' '/^hostname:/{print $2}' | grep -qx "$CT_HOSTNAME"; then
      echo "$id"; return
    fi
  done
}

next_free_ctid() {
  if [ -n "$CT_ID" ]; then echo "$CT_ID"; return; fi
  pvesh get /cluster/nextid 2>/dev/null || {
    local max
    max=$(pct list 2>/dev/null | awk 'NR>1 {print $1}' | sort -n | tail -1)
    echo $(( ${max:-100} + 1 ))
  }
}

# Bevorzugt Thin-Pools (local-lvm) statt dir-Storages: neue Container landen
# automatisch auf dem großen Pool, nie auf der Host-Root-Platte.
pick_storage() {
  if [ -n "$CT_STORAGE" ]; then echo "$CT_STORAGE"; return; fi
  # Wichtig: KEIN -F'[[:space:]]+' – pvesm status rückt mit führenden Leerzeichen
  # ein, wodurch ein explizites -F ein leeres erstes Feld erzeugt und alle
  # Spalten verschiebt. Der Default-Modus von awk trimmt führenden Whitespace:
  # $1=Name  $2=Typ (thin|dir|…)  $3=Status (active|…).
  local name
  name="$(pvesm status 2>/dev/null | awk 'NR>1 && $3=="active" && $2=="thin" {print $1; exit}')"
  [ -n "$name" ] || name="$(pvesm status 2>/dev/null | awk 'NR>1 && $3=="active" && $2=="dir" {print $1; exit}')"
  if [ -z "$name" ]; then
    msg_error "Kein aktiver Storage (Typ thin/dir) gefunden. Verfügbare Storages:"
    pvesm status 2>/dev/null | sed 's/^/    /' >&2 || true
    die "Bitte Storage explizit angeben: --storage <name>"
  fi
  echo "$name"
}

pick_template() {
  # Bewusst NUR Debian 12: bringt Python 3.11, exakt das Upstream-Ziel
  # (pyproject: python ^3.11, Dockerfile: python:3.11-slim).
  local arch ref
  arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
  ref="$(pveam list local 2>/dev/null \
        | grep -oE "vztmpl/debian-12-standard[^ ]*_${arch}\.tar\.zst" \
        | sort -rV | head -1 || true)"
  if [ -z "$ref" ]; then
    msg_info "Kein Debian-12-Template vorhanden – lade herunter"
    pveam download local "debian-12-standard_${arch}.tar.zst" >/dev/null 2>&1 || true
    ref="$(pveam list local 2>/dev/null \
          | grep -oE "vztmpl/debian-12-standard[^ ]*_${arch}\.tar\.zst" \
          | sort -rV | head -1 || true)"
  fi
  [ -n "$ref" ] || die "Kein Debian-12-Template gefunden (pveam download local …)"
  echo "local:$ref"
}

verify_ct_started() {
  local id=$1 status
  status="$(pct status "$id" 2>/dev/null | awk '{print $2}')"
  [ "$status" = "running" ] || die "Container $id läuft nicht (Status: ${status:-unbekannt})"
  msg_ok "Container $id läuft"
}

wait_ct_network() {
  local id=$1
  for _ in $(seq 1 30); do
    if pct exec "$id" -- getent hosts deb.debian.org >/dev/null 2>&1; then
      msg_ok "Netz im Container erreichbar"
      return 0
    fi
    sleep 2
  done
  die "Container $id bekommt keinen Netzwerkzugang (DNS/DHCP prüfen)"
}

ct_ip() {
  pct exec "$1" -- hostname -I 2>/dev/null | awk '{print $1}'
}

do_status() {
  local id ip
  id="$(find_ct_by_hostname)"
  if [ -z "$id" ]; then msg_warn "Kein Container '$CT_HOSTNAME' vorhanden"; exit 0; fi
  echo "Container: $id"
  pct status "$id" || true
  ip="$(ct_ip "$id")"
  echo "IP: ${ip:-unbekannt}"
  echo "Web-UI: http://${ip:-<ip>}:$WEB_PORT"
  echo "DNS (Test): dig @${ip:-<ip>} example.com"
  pct exec "$id" -- systemctl is-active filterdns 2>/dev/null || true
  pct exec "$id" -- sh -c 'curl -s -m 3 http://127.0.0.1:8080/api/health; echo' 2>/dev/null || true
}

do_uninstall() {
  local id
  id="$(find_ct_by_hostname)"
  [ -n "$id" ] || die "Kein Container '$CT_HOSTNAME' vorhanden"
  if [ "$ASSUME_YES" -ne 1 ]; then
    read -r -p "Container $id ($APP_NAME) inkl. Datenbank wirklich löschen? [j/N] " reply
    case "$reply" in j|ja|J|Ja|YES|yes|y) ;; *) echo "Abbruch."; exit 0 ;; esac
  fi
  pct stop "$id" >/dev/null 2>&1 || true
  pct destroy "$id" || die "Container $id konnte nicht gelöscht werden"
  msg_ok "Container $id gelöscht"
}

download_inner() {
  local stage=$1 ok=0 base
  for base in "https://raw.githubusercontent.com/HatchetMan111/DNS-Filter-Server/main" \
              "https://cdn.jsdelivr.net/gh/HatchetMan111/DNS-Filter-Server@main"; do
    if wget -qLO "$stage/inner.sh" "$base/install/filterdns-inner.sh" 2>/dev/null; then
      ok=1; break
    fi
  done
  [ "$ok" -eq 1 ] || die "filterdns-inner.sh nicht von GitHub ladbar (Repo schon gepusht?)"
  grep -q "FILTERDNS-INNER-VERSION" "$stage/inner.sh" \
    || die "Inner-Skript ohne Versions-Marker – CDN-Lag? Bitte erneut versuchen."
}

download_upstream() {
  local stage=$1 ok=0 base
  for base in "https://codeload.github.com/${UPSTREAM_REPO}/tar.gz/refs/heads/main" \
              "https://github.com/${UPSTREAM_REPO}/archive/refs/heads/main.tar.gz"; do
    if wget -qO "$stage/upstream.tar.gz" "$base" 2>/dev/null; then ok=1; break; fi
  done
  [ "$ok" -eq 1 ] || die "FilterDNS-Upstream-Tarball nicht ladbar"
}

do_install() {
  local existing ctid storage template
  existing="$(find_ct_by_hostname)"
  if [ -n "$existing" ]; then
    msg_info "Container '$CT_HOSTNAME' existiert bereits ($existing) – Update-Modus"
    MODE="update"
    CT_ID="$existing"
  fi

  ctid="${CT_ID:-$(next_free_ctid)}"
  CT_ID="$ctid"
  storage="$(pick_storage)"
  [ -n "$storage" ] || die "Storage-Erkennung lieferte leeren Namen – bitte --storage <name> setzen"
  template="${CT_TEMPLATE:-$(pick_template)}"

  if [ "$MODE" = "update" ]; then
    msg_info "Aktualisiere Container $ctid"
    [ "$(pct status "$ctid" 2>/dev/null | awk '{print $2}')" = "running" ] || pct start "$ctid" >/dev/null 2>&1 || true
  else
    msg_info "Erstelle Container $ctid (Storage: $storage, Template: $template)"
    # Nativ statt Docker → keine nesting/keyctl-Features nötig.
    pct create "$ctid" "$template" \
      --hostname "$CT_HOSTNAME" \
      --cores "$CT_CORES" \
      --memory "$CT_MEMORY" \
      --swap "$CT_SWAP" \
      --rootfs "${storage}:${CT_ROOTFS}" \
      --net0 "name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP:-dhcp},firewall=0" \
      --unprivileged "$UNPRIVILEGED" \
      --onboot 1 \
      --start 1 \
      --description "${APP_NAME} – eigener DNS-Filter mit Profilen (UI:8080, DNS:53, DoH:443, DoT:853)" \
      --tags "filterdns" || die "pct create fehlgeschlagen"
    msg_ok "Container $ctid erstellt"
  fi

  verify_ct_started "$ctid"
  wait_ct_network "$ctid"

  msg_info "Lade Skripte + FilterDNS-Upstream"
  STAGE_DIR="$(mktemp -d)"
  trap 'rm -rf "${STAGE_DIR:-}"' EXIT
  local stage="$STAGE_DIR"
  download_inner "$stage"
  download_upstream "$stage"

  local work
  work="$(mktemp -d)"
  tar -xzf "$stage/upstream.tar.gz" -C "$work" --strip-components=1 || die "Upstream entpacken fehlgeschlagen"
  [ -f "$work/filterdns/__main__.py" ] && [ -f "$work/web/package.json" ] \
    || die "Upstream-Tarball unvollständig (filterdns/ oder web/ fehlt) – falsches Repo/Branch?"

  msg_info "Übertrage Dateien in Container $ctid"
  local app_tar="$stage/app.tar.gz"
  # poetry.lock ist upstream per .gitignore ausgeschlossen und fehlt im
  # Tarball → nur mitpacken, wenn vorhanden. Ohne Lock löst Poetry die
  # Abhängigkeiten im Inner-Skript frisch auf (lokal verifiziert).
  local -a tar_items=(filterdns web alembic alembic.ini blocklists.yaml pyproject.toml)
  if [ -f "$work/poetry.lock" ]; then
    tar_items+=(poetry.lock)
  else
    msg_warn "Upstream ohne poetry.lock (per .gitignore ausgeschlossen) – Abhängigkeiten werden frisch aufgelöst"
  fi
  tar -czf "$app_tar" -C "$work" "${tar_items[@]}" \
    || die "App-Tarball fehlgeschlagen"
  pct push "$ctid" "$app_tar" /root/filterdns-src.tar.gz --perms 0644 >/dev/null
  pct exec "$ctid" -- mkdir -p /root/filterdns-src >/dev/null
  pct exec "$ctid" -- tar -xzf /root/filterdns-src.tar.gz -C /root/filterdns-src >/dev/null
  pct push "$ctid" "$stage/inner.sh" /root/filterdns-inner.sh --perms 0700 >/dev/null

  if [ -n "$TLS_CERT" ]; then
    msg_info "Übertrage TLS-Zertifikat (DoH/DoT)"
    pct exec "$ctid" -- mkdir -p /etc/filterdns/tls >/dev/null
    pct push "$ctid" "$TLS_CERT" /etc/filterdns/tls/cert.pem --perms 0644 >/dev/null
    pct push "$ctid" "$TLS_KEY" /etc/filterdns/tls/key.pem --perms 0640 >/dev/null
    pct exec "$ctid" -- sh -c 'chown root:filterdns /etc/filterdns/tls/key.pem 2>/dev/null || true; chmod 0640 /etc/filterdns/tls/key.pem' >/dev/null
  fi

  msg_info "Führe Installation im Container aus (kann einige Minuten dauern – Blocklisten + Frontend-Build)"
  LOG_FILE="${LOG_FILE:-/tmp/filterdns-install.log}"
  if ! pct exec "$ctid" -- env \
      FILTERDNS_DOMAIN="$FD_DOMAIN" \
      FILTERDNS_UPSTREAM_DNS="$FD_UPSTREAM" \
      FILTERDNS_ADMIN_PASSWORD="$FD_ADMIN_PASSWORD" \
      FILTERDNS_PUBLIC_URL="$FD_PUBLIC_URL" \
      APP_PORT="$WEB_PORT" \
      TZ="$TZ_NAME" \
      bash -c "set -o pipefail; bash /root/filterdns-inner.sh 2>&1 | tee /var/log/filterdns-setup.log"
  then
    msg_error "Inneres Skript fehlgeschlagen – Details siehe oben"
    [ "$DEBUG" -eq 1 ] || msg_error "Erneut mit --debug starten für bash -x"
    exit 1
  fi

  verify_installation "$ctid"

  local ip url
  ip="$(ct_ip "$ctid")"
  url="http://${ip:-<container-ip>}:$WEB_PORT"
  echo
  local bar="──────────────────────────────────────────────────────────────"
  echo "${C_OK}${C_BOLD}╭${bar:0:62}╮${C_RESET}"
  echo "${C_OK}${C_BOLD}│ ✅  INSTALLATION ERFOLGREICH                            │${C_RESET}"
  echo "${C_OK}├${bar:0:62}┤${C_RESET}"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Web-UI:${C_RESET}    %-44s ${C_OK}│${C_RESET}\n" "$url"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}DNS-Server: ${C_RESET} %-41s ${C_OK}│${C_RESET}\n" "${ip:-<ip>}:53 (UDP/TCP)"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Container:${C_RESET} %-44s ${C_OK}│${C_RESET}\n" "$ctid ($CT_HOSTNAME)"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Admin-Passwort: gespeichert in /root/filterdns-admin.txt${C_RESET}\n"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Anzeigen:${C_RESET}  %-44s ${C_OK}│${C_RESET}\n" "pct exec $ctid -- cat /root/filterdns-admin.txt"
  echo "${C_OK}├${bar:0:62}┤${C_RESET}"
  printf "${C_OK}│${C_RESET}  ${C_BOLD}Logs:${C_RESET}      %-44s ${C_OK}│${C_RESET}\n" "pct exec $ctid -- journalctl -u filterdns -n 30"
  echo "${C_OK}${C_BOLD}╰${bar:0:62}╯${C_RESET}"
  echo
  echo "  ${C_BOLD}Erste Schritte:${C_RESET}"
  echo "    1. UI öffnen, mit Admin-Passwort einloggen, Profil erstellen (z. B. 'test')"
  echo "    2. Gerät als DNS53-Client: Gerät-IP im Profil verknüpfen, DNS auf ${ip:-<container-ip>} zeigen"
  echo "    3. Test:  dig @${ip:-<container-ip>} example.com  (und eine gesperrte Domain)"
  echo
  msg_warn "FilterDNS ist jung (v0.1.0, 1 Entwickler) – erst Test-LXC, nicht sofort Haus-DNS."
  msg_warn "UI-Port 8080 niemals ins Internet exponieren. Upstream-DNS läuft per Klartext-UDP."
  echo
}

verify_installation() {
  local id=$1
  msg_info "Verifiziere Installation"

  if ! pct exec "$id" -- systemctl is-active --quiet filterdns; then
    msg_error "Service filterdns läuft nicht"
    pct exec "$id" -- journalctl -u filterdns -n 30 --no-pager >&2 || true
    die "Verifikation fehlgeschlagen"
  fi
  msg_ok "Service filterdns ist aktiv"

  # Erster Start lädt Blocklisten – Hypercorn-Startup-Timeout ist upstream 300 s,
  # daher großzügig warten.
  local code="" _
  for _ in $(seq 1 90); do
    code="$(pct exec "$id" -- curl -s -o /dev/null -w '%{http_code}' -m 4 "http://127.0.0.1:$WEB_PORT/api/health" 2>/dev/null || true)"
    [ "$code" = "200" ] && break
    sleep 2
  done

  if [ "$code" = "200" ]; then
    msg_ok "Web-UI antwortet (HTTP 200 auf Port $WEB_PORT)"
  else
    msg_warn "Web-UI antwortet (noch) nicht (HTTP ${code:-keine Antwort}) – Blocklisten-Ladung prüfen:"
    pct exec "$id" -- journalctl -u filterdns -n 30 --no-pager >&2 || true
    die "Verifikation fehlgeschlagen"
  fi

  if pct exec "$id" -- systemctl is-enabled --quiet filterdns 2>/dev/null; then
    msg_ok "Service ist für Autostart aktiviert (reboot-sicher)"
  else
    msg_warn "Service ist NICHT für Autostart aktiviert"
  fi

  local ip
  ip="$(ct_ip "$id")"
  if pct exec "$id" -- sh -c "dig +short +time=3 +tries=1 @127.0.0.1 example.com" >/dev/null 2>&1; then
    msg_ok "DNS53-Testauflösung läuft (127.0.0.1:53)"
  else
    msg_warn "DNS53-Testauflösung lokal nicht erfolgreich – Upstream/Logs prüfen (journalctl -u filterdns)"
  fi
  [ -n "$ip" ] && msg_info "Container-IP: $ip"
}

main() {
  header
  parse_args "$@"
  require_host_prereqs

  case "$MODE" in
    status)    do_status; exit 0 ;;
    uninstall) do_uninstall; exit 0 ;;
  esac

  do_install
}

main "$@"
