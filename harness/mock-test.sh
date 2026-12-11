#!/usr/bin/env bash
# Mock-Test für den FilterDNS-Installer (äußeres Skript).
# Stubb pct/pveam/pvesm/pvesh/wget, damit der Host-Ablauf komplett ohne
# echten Proxmox durchläuft. Prüft: CT-Anlage, Upstream-Stage, pct push
# von Inner-Skript + Upstream-Tarball, Inner-Ausführung, Verifikation,
# Abschluss-Summary.
set -Eeuo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="$WORK/stubs"; mkdir -p "$STUBS"
export MOCK_LOG="$WORK/calls.log"; : > "$MOCK_LOG"
export MOCK_REPO="$REPO_DIR"

fail() { echo "FAIL: $*" >&2; exit 1; }

# ── pct-Stub ────────────────────────────────────────────────────────────────
cat > "$STUBS/pct" <<'EOF'
#!/usr/bin/env bash
echo "pct $*" >> "$MOCK_LOG"
case "${1:-}" in
  list)    printf 'VMID        Status     Lock         Name\n999         running                 other\n'; exit 0 ;;
  config)  echo "hostname: otherhost"; exit 0 ;;
  status)  echo "status: running"; exit 0 ;;
  create)  exit 0 ;;
  push)    exit 0 ;;
  exec)
    shift; shift 2>/dev/null || true   # $1=ctid, $2=--  (rest ignorieren)
    args="$*"
    case "$args" in
      *hostname*"-I"*) echo "10.120.1.200"; exit 0 ;;
      *http_code*)      echo "200"; exit 0 ;;
      *)                exit 0 ;;
    esac
    ;;
esac
exit 0
EOF

# ── pvesm-Stub: $1=Name $2=Typ(thin) $3=Status(active) erwartet ────────────
cat > "$STUBS/pvesm" <<'EOF'
#!/usr/bin/env bash
echo "pvesm $*" >> "$MOCK_LOG"
printf 'Name    Type    Status   Total Used Available\n'
printf 'local-lvm thin    active   1000  10   990\n'
exit 0
EOF

# ── pveam-Stub ──────────────────────────────────────────────────────────────
cat > "$STUBS/pveam" <<'EOF'
#!/usr/bin/env bash
echo "pveam $*" >> "$MOCK_LOG"
if [ "${1:-}" = "list" ]; then
  echo "vztmpl/debian-12-standard_12.7-1_amd64.tar.zst"
fi
exit 0
EOF

# ── pvesh-Stub ──────────────────────────────────────────────────────────────
cat > "$STUBS/pvesh" <<'EOF'
#!/usr/bin/env bash
echo "pvesh $*" >> "$MOCK_LOG"
echo "999"
exit 0
EOF

# ── wget-Stub: Inner-Skript lokal kopieren, Upstream als Mini-Tarball ──────
cat > "$STUBS/wget" <<'EOF'
#!/usr/bin/env bash
echo "wget $*" >> "$MOCK_LOG"
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -O|-qO|-qLO) out="$2"; shift 2 ;;
    -O-*) out="${1#-O}"; shift ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  *filterdns-inner.sh*)
    cp "$MOCK_REPO/install/filterdns-inner.sh" "$out" ;;
  *zkmkarlsruhe/filterdns*)
    fix="$(mktemp -d)"
    mkdir -p "$fix/filterdns-main/filterdns" "$fix/filterdns-main/web" "$fix/filterdns-main/alembic"
    : > "$fix/filterdns-main/filterdns/__main__.py"
    : > "$fix/filterdns-main/web/package.json"
    : > "$fix/filterdns-main/alembic.ini"
    : > "$fix/filterdns-main/blocklists.yaml"
    : > "$fix/filterdns-main/pyproject.toml"
    # Bewusst KEIN poetry.lock – wie upstream (per .gitignore ausgeschlossen)
    tar -czf "$out" -C "$fix" filterdns-main
    rm -rf "$fix" ;;
  *) echo "wget-stub: unbekannte URL $url" >&2; exit 1 ;;
esac
EOF
chmod +x "$STUBS"/*

# ── Syntax-Checks ───────────────────────────────────────────────────────────
bash -n "$REPO_DIR/install/filterdns.sh"       || fail "bash -n filterdns.sh"
bash -n "$REPO_DIR/install/filterdns-inner.sh" || fail "bash -n filterdns-inner.sh"
bash -n "$REPO_DIR/harness/mock-test.sh"       || fail "bash -n mock-test.sh"
echo "✓ Syntax OK"

# ── Äußeres Skript im Mock laufen lassen ────────────────────────────────────
# Outer verlangt EUID 0 → als Nicht-root per User-Namespace faken.
RUNNER=(bash)
if [ "$EUID" -ne 0 ] && command -v unshare >/dev/null 2>&1; then
  RUNNER=(unshare -Ur bash)
fi
if ! PATH="$STUBS:$PATH" "${RUNNER[@]}" "$REPO_DIR/install/filterdns.sh" --yes > "$WORK/outer.log" 2>&1; then
  echo "--- outer.log (letzte 40 Zeilen) ---" >&2
  tail -n 40 "$WORK/outer.log" >&2 || true
  echo "--- calls.log ---" >&2
  cat "$MOCK_LOG" >&2 || true
  fail "Outer-Skript ist im Mock fehlgeschlagen"
fi

grep -q "Container 999 erstellt" "$WORK/outer.log"            || fail "CT-Erstellung fehlt im Log"
grep -q "INSTALLATION ERFOLGREICH" "$WORK/outer.log"          || fail "Erfolgs-Summary fehlt"
grep -q "^pct create 999" "$MOCK_LOG"                         || fail "pct create nicht aufgerufen"
grep -q "debian-12-standard" "$MOCK_LOG"                      || fail "kein Debian-12-Template gewählt"
grep -q "push .*filterdns-inner.sh\|push .*inner.sh" "$MOCK_LOG" || fail "Inner-Skript nicht gepusht"
grep -q "filterdns-src.tar.gz" "$MOCK_LOG"                    || fail "Upstream-Tarball nicht gepusht"
grep -q "tar -xzf /root/filterdns-src.tar.gz -C /root/filterdns-src" "$MOCK_LOG" || fail "Quell-Tarball wird nicht im CT entpackt"
grep -q "Web-UI antwortet (HTTP 200" "$WORK/outer.log"        || fail "Health-Verifikation fehlt"
grep -q "ohne poetry.lock" "$WORK/outer.log"                  || fail "Warnung zum fehlenden poetry.lock fehlt"
grep -q "FILTERDNS-INNER-VERSION" "$REPO_DIR/install/filterdns-inner.sh" || fail "Versions-Marker fehlt"

echo "✓ Mock-Test bestanden"
echo "  CT-Anlage, Upstream-Stage, Push, Verifikation & Summary laufen im Mock durch."
