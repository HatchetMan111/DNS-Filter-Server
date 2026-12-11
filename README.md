# DNS-Filter-Server

Proxmox-LXC-Einzeiler-Installer für den selbst-gehosteten DNS-Filter
[filterdns](https://github.com/zkmkarlsruhe/filterdns) (ZKM Karlsruhe) –
**nativ installiert, ohne Docker** (Debian 12 + Python 3.11 + PostgreSQL,
systemd-Dienst, SvelteKit-Web-UI).

Repo: <https://github.com/HatchetMan111/DNS-Filter-Server>

FilterDNS ist das AEU-DNS-Modell zum Selberhosten: verschlüsseltes DNS
(DoH/DoT/DNS53) mit **Profilen** (z. B. `zuhause.filterdns.example.com`),
Werbung-/Tracker-/Malware-Filterung pro Profil, eigenen Allow/Deny-Regeln,
Geräte-Verknüpfung per IP, Query-Log und SvelteKit-Web-UI.

> ⚠️ **Alter/Status:** Upstream ist jung (v0.1.0, ein Entwickler, ~1 Stern).
> Als Test-LXC in einem eigenen VLAN betreiben und erst nach Prüfung als
> Haus-DNS verwenden. Die Admin-UI (8080) niemals ins Internet exponieren.

## Einzeiler

Auf dem **Proxmox-Host als root** ausführen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DNS-Filter-Server/main/install/filterdns.sh)"
```

## Optionen

Direkt hinter dem schließenden Anführungszeichen anhängen:

| Option | Beschreibung |
|---|---|
| `--id <n>` | CT-ID (Default: nächste freie) |
| `--hostname <name>` | Hostname (Default: `filterdns`) |
| `--storage <name>` | Storage (Default: erster aktiver Thin-Pool, sonst dir) |
| `--cores/--memory/--swap/--rootfs` | Ressourcen (Default: 2 / 2048 MB / 512 MB / 10 GB) |
| `--bridge <br>` | Bridge (Default: `vmbr0`) |
| `--ip <ip/cidr>` | Statische IP (Default: DHCP) |
| `--domain <domain>` | FilterDNS-Domain, z. B. `dns.example.com` (Default: `filterdns.lan`) |
| `--upstream <ips>` | Upstream-DNS, kommagetrennt (Default: `1.1.1.1,8.8.8.8`) |
| `--admin-password <pw>` | Admin-Passwort (Default: wird generiert, siehe unten) |
| `--public-url <url>` | Öffentliche URL für Onboarding-Links (optional) |
| `--tls-cert/--tls-key <pfad>` | Wildcard-Zertifikat für DoH/DoT (optional, Host-Pfade) |
| `--update` | Bestehenden Container aktualisieren (Env/Datenbank bleiben) |
| `--status` | Status anzeigen |
| `--uninstall` | Container inkl. Datenbank löschen (mit Rückfrage) |
| `--yes` | Rückfragen überspringen |
| `--debug` | bash -x-Trace |

Beispiel mit eigener Domain + Upstream über einen lokalen Unbound:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DNS-Filter-Server/main/install/filterdns.sh)" -- --domain dns.example.com --upstream 10.120.1.50
```

## Was der Installer tut

**Host (`install/filterdns.sh`):**
1. Prüft Proxmox-Umgebung, findet nächsten freien CT-ID-/Storage-/Template-Wert
2. Erstellt unprivilegiertes **Debian-12-LXC** (2 GB RAM, 10 GB) – Debian 12
   bringt Python 3.11, exakt das Upstream-Ziel (`pyproject.toml`, Dockerfile)
3. Lädt Inner-Skript + aktuellen FilterDNS-Upstream (`main`) von GitHub,
   pusht beides in den Container (optional auch TLS-Zertifikate)
4. Führt das Inner-Skript im Container aus und verifiziert Service + UI + DNS

**Container (`install/filterdns-inner.sh`, nativ, kein Docker):**
- Pakete: Python 3.11 + venv, PostgreSQL, Node **20** (Tarball von nodejs.org,
  Debian 12 liefert nur Node 18)
- systemd-resolved-Stub-Listener (`127.0.0.53:53`) wird abgeschaltet
- Frontend mit `npm ci && npm run build` gebaut → `filterdns/static/`
- Python-Deps per Poetry 1.7.1 (aus `poetry.lock`, falls vorhanden – fehlt
  upstream, siehe unten; sonst frische Auflösung)
- PostgreSQL: Datenbank `filterdns` + User, Zufallspasswörter
- Env-Datei `/etc/filterdns/filterdns.env` (0640) mit Domain, Upstream,
  Admin-Passwort, `SECRET_KEY`; Alembic-Migrationen `upgrade head`
- systemd-Dienst `filterdns` als eigener User, `AmbientCapabilities=
  CAP_NET_BIND_SERVICE` (Ports 53/443/853), `Restart=on-failure`, Autostart

### Bekannte Upstream-Bugs (werden vom Installer abgefangen)

- **`poetry.lock` fehlt im Repo** (ebenfalls per `.gitignore` ausgeschlossen,
  im Live-Lauf gefunden): Der Installer packt es nur mit, wenn vorhanden,
  und Poetry löst die Abhängigkeiten sonst frisch auf (`pyproject.toml`-Ranges).
  Versionen können daher vom Upstream-Stand abweichen. Sobald Upstream ein
  Lockfile committed, greift automatisch wieder die gepinnte Variante.

- **Upstream-DNS-Format:** Die Upstream-Compose setzt
  `FILTERDNS_UPSTREAM_DNS=1.1.1.1,8.8.8.8` (Komma) – damit **crasht** die App
  beim Start (pydantic-settings erwartet JSON-Listenformat, lokal verifiziert).
  Der Installer schreibt deshalb `["1.1.1.1","8.8.8.8"]` in die Env-Datei;
  `--upstream 1.1.1.1,8.8.8.8` darfst du trotzdem komma-getrennt angeben.

An Upstreams HEAD fehlt `web/src/lib/stores.ts` im Repo (die globale
`.gitignore`-Regel `lib/` hat sie verschluckt), der Frontend-Build schlägt
ohne sie fehl. Das Inner-Skript legt nur dann einen kompatiblen Shim an
(`toasts`-Store + `isAdmin`), wenn die Datei fehlt – sobald Upstream sie
mitliefert, greift automatisch die echte Datei.

- **Alembic-Treiber:** Bei frischer Auflösung ohne `poetry.lock` landet
  SQLAlchemy ≥ 2.1 im venv, dessen Default-Postgres-Treiber das
  `psycopg`-Modul (v3) ist – das ist upstream nicht installiert, die
  Migrationen crashen mit `ModuleNotFoundError: No module named 'psycopg'`.
  Der Installer fährt Alembic deshalb explizit mit
  `postgresql+psycopg2://` (Treiber ist per `psycopg2-binary` vorhanden).
  Die App selbst nutzt weiter `postgresql://` über asyncpg.

- **Blocklisten-Katalog teilweise rot:** Viele der ~105 im Upstream
  hinterlegten Listen-URLs liefern aktuell 404/410 (im Journal als
  `Failed to fetch blocklist` sichtbar). Der Fetcher läuft weiter, statt
  abzubrechen – im Live-Lauf luden **60 Listen mit ~3,46 Mio. Domains**,
  der Erststart (und jeder Neustart) dauert dadurch einige Minuten, bis
  die API antwortet. Maßgeblich ist `/api/health`
  (`blocklists_loaded`, `total_blocked_domains`), nicht die Fehlerzeilen.

#### Live-Lauf-Hinweise (Proxmox-spezifisch, im Installer bereits behandelt)

- `pct exec` liefert ein `PATH` **ohne** `/usr/local/bin` – Node liegt dort
  per Symlink. Das Inner-Skript stellt `/usr/local/bin` deshalb selbst
  vorne in den `PATH` (sonst: `node: command not found` trotz Installation).
- Der Quell-Tarball wird vom äußeren Skript im CT nach
  `/root/filterdns-src` entpackt; das Inner-Skript hat zusätzlich einen
  Fallback, der ihn bei Bedarf selbst entpackt.

## Ports

| Port | Dienst |
|---|---|
| 53/tcp+udp | DNS53 (Legacy) |
| 443 | DoH (nur mit TLS-Zertifikat) |
| 853 | DoT (nur mit TLS-Zertifikat) |
| 8080 | Web-UI + API |

## Erste Schritte

1. Admin-Passwort abholen (nur im Container, chmod 600):
   `pct exec <ctid> -- cat /root/filterdns-admin.txt`
   Beim Erstinstall wird das Passwort zusätzlich im Installations-Log gezeigt.
2. UI öffnen: `http://<container-ip>:8080` → Admin-Login → Profil erstellen
   (z. B. `test`) → Blocklisten aktivieren (Hagezi etc.) → Regeln nach Bedarf.
3. **Testgerät** als DNS53-Client: Geräte-IP im Profil verknüpfen, am Gerät
   DNS-Server = Container-IP eintragen.
4. Prüfen: `dig @<container-ip> example.com` und danach eine gesperrte Domain.
5. Erst wenn alles läuft: FritzBox/Router-DNS umstellen – **nicht vergessen**:
   Wenn der Container mal ausfällt, hat das Netz kein DNS mehr (Fallback
   eintragen oder zweiter Resolver).

Für DoH/DoT brauchst du eine echte Domain + **Wildcard-Zertifikat**
(`*.deine-domain.de` deckt die Profil-Subdomains `profil.deine-domain.de` ab),
installierbar per Einzeiler mit `--update --tls-cert … --tls-key …`.

> Hinweis (Upstream): Die Admin-Session nutzt ein Secure-Cookie. Klappt der
> Login über die LAN-IP per HTTP nicht dauerhaft, einfach per SSH-Tunnel auf
> `localhost:8080` zugreifen oder TLS-UI hinter einem Reverse Proxy nutzen.

## Update

Vom Proxmox-Host:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DNS-Filter-Server/main/install/filterdns.sh)" -- --update
```

Oder direkt im Container: `filterdns-update` (lädt Upstream-`main` frisch
und lässt das Inner-Skript erneut laufen; Env-Datei + Datenbank bleiben).

## Deinstallieren

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/DNS-Filter-Server/main/install/filterdns.sh)" -- --uninstall
```

Löscht den ganzen Container inkl. Datenbank.

## Logs / Fehlersuche

- Container-Setup-Log: `/var/log/filterdns-setup.log` (im CT)
- Service: `pct exec <ctid> -- journalctl -u filterdns -n 50`
- Health/Status: `curl http://<container-ip>:8080/api/health`
  (`blocklists_loaded`, `total_blocked_domains` – verlässlichste Aussage,
  ob Filterung aktiv ist)
- Typische Fehler: Port 53 belegt (Stub nicht abgeschaltet) →
  `ss -tlnup | grep :53`; UI antwortet nicht → Blocklisten-Ladung beim
  Start kann einige Minuten dauern (auch nach Reboot), `Failed to fetch
  blocklist`-Zeilen im Journal sind bei den aktuell rotten Upstream-URLs
  erwartbar und kein Grund zur Sorge, solange Health `healthy` meldet.

## Teststand

- `bash -n` + ShellCheck (`-S warning`) sauber
- Mock-Harness (`harness/mock-test.sh`, pct/pveam/pvesm/pvesh/wget-Stubs):
  CT-Anlage, Staging, Push und Verifikation des *äußeren* Skripts grün.
  Grenze: Das Mock führt das Inner-Skript nicht echt aus – dafür gab es
  die Einzelverifikationen unten + den Live-Lauf.
- Lokal verifiziert: SvelteKit-Frontend-Build (mit Shim), Poetry-
  Dependency-Installation, Settings-Parsing (JSON-Upstream-Format)
- **Live-Lauf 2026-12-11:** Vollinstallation in einem Debian-12-LXC auf
  Proxmox (CT 112) bis `INSTALLATION ERFOLGREICH` durchgelaufen;
  danach extern geprüft: Health `healthy` (60 Blocklisten, ~3,46 Mio.
  Domains), Web-UI HTTP 200, DNS53 löst auf und blockiert
  (Testdomain → Sinkhole statt echter IP)
- **Reboot-Test 2026-12-11:** CT neu gestartet → Dienste kommen aktiv
  hoch (Autostart), API nach ~40 s wieder `healthy`, DNS-Filterung
  unverändert aktiv
- Alle dabei gefundenen Fehler sind als Fixes im Installer gelandet
  (siehe „Bekannte Upstream-Bugs“ + Live-Lauf-Hinweise oben)

## Ressourcen

2 vCPU, 2048 MB RAM (Blocklisten im Speicher), 10 GB Disk.
Proxmox-Template: `debian-12-standard` (wird bei Bedarf heruntergeladen).

## Quellen

- Upstream: <https://github.com/zkmkarlsruhe/filterdns> (MIT)
- Vorlage Installer-Stil: eigene Proxmox-Projekte (MediathekLoader u. a.)
