# Wednesday – Proxmox LXC Installer

One-Click-Installer für **Wednesday** ([InaGavazova/wednesday](https://github.com/InaGavazova/wednesday), AGPL-3.0): eine selbstgehostete, kostenlose Alternative zu großen Projektmanagement-Plattformen – Boards (Tabelle, Kanban, Gantt, Kalender, Karten), Automatisierungen, Team (@Mentions, Benachrichtigungen, „My work“), Read-only-Client-Links, Branding, MCP-Anbindung für KI-Agenten. Eine SQLite-Datei + ein Upload-Ordner auf dem eigenen Server, kein Tracking.

Als **unprivilegierter Debian-13-LXC** (Fallback Debian 12) auf Proxmox VE – **kein Docker**. Node.js 24 LTS kommt SHA256-geprüft von nodejs.org, die App wird als Git-Release-Tag installiert, gebaut und als gehärteter systemd-Service betrieben.

![Vorschaubild der Web-UI von Wednesday](docs/preview.png)

<details>
<summary>Mobile Ansicht (390×844, „My work“)</summary>

![Mobile Ansicht der Web-UI von Wednesday](docs/preview-mobile.png)

</details>

## Installation (auf dem Proxmox-Host als root)

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh?ts=$(date +%s))"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen, mit `--`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh?ts=$(date +%s))" -- \
  --id 150 --ip 10.120.1.50/24 --gateway 10.120.1.1 --port 4000
```

Das `?ts=$(date +%s)` ist Absicht: es umgeht den teils verzögerten Raw-CDN-Cache (Fastly) nach Pushes, damit immer das aktuelle Skript geladen wird.

Komplett ohne Rückfragen:

```bash
CTID=150 CPU=2 RAM=2048 DISK=6 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh?ts=$(date +%s))" -- --non-interactive
```

## Was das Script tut

1. Prüft `pveam`, wählt das **Debian-13-Template** passend zur Host-Architektur (`amd64`/`arm64`, Fallback Debian 12) und lädt es in den Template-Storage (`local`).
2. Wählt den Rootfs-Storage automatisch: Thin-Pools (`lvmthin`/`zfs`/`btrfs`) zuerst, aber nur mit 25 % (min. 5 GB) Reserve; sonst `dir`/`lvm`, sofern genug Platz ist – sonst Abbruch **vor** `pct create`.
3. Ermittelt das neueste Upstream-Release (`InaGavazova/wednesday`, Fallback `v1.0.1`) und installiert genau diesen Git-Tag (per `--version` überschreibbar, auch `main`).
4. Erstellt einen **unprivilegierten** LXC (`nesting=1,keyctl=1`, `onboot=1`, `start=1`, Hostname `wednesday`), prüft `onboot` explizit nach.
5. Installiert im Container `ca-certificates curl git xz-utils` (apt-Lock-Retry), legt den Systemuser `wednesday` an.
6. Lädt **Node.js 24 LTS** von nodejs.org (`latest-v24.x`), verifiziert die **SHA256** gegen `SHASUMS256.txt` und installiert es nach `/opt/node` (Symlinks in `/usr/local/bin`).
7. Klont die App nach `/opt/wednesday`, führt `npm ci --omit=dev` und `npm run build` (esbuild: `public/app.js`, `public/wednesday-mcp.mjs`) als Dienstuser aus.
8. Schreibt `/opt/wednesday/.env` (0600, `wednesday:wednesday`): `HOST=0.0.0.0`, `PORT`, `TZ`, `DB_FILE`, `UPLOAD_DIR`, generierter **`SETUP_CODE`**; optional `PUBLIC_URL` + `TRUST_PROXY=1` bei `--public-url`.
9. Schreibt die gehärtete systemd-Unit `wednesday.service` (`ProtectSystem=strict`, `ProtectHome`, `PrivateTmp`, `NoNewPrivileges`, `RestrictAddressFamilies`, `ReadWritePaths=/opt/wednesday/data /opt/wednesday/backups`), startet sie und aktiviert Autostart.
10. Verifiziert `systemctl is-active`, `GET /api/health` (HTTP 200, `{"ok":true,…}`) und `GET /` (HTTP 200) vom Proxmox-Host und zeigt URL, **Setup-Link**, Root-Passwort sowie Update-/Status-/Uninstall-Kommandos an.

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Standard (empfohlen, kleines Team bis ~10 Nutzer) | 2 | 2048 MB | 6 GB |
| Mehr Nutzer / viele Uploads / große Boards | 2 | 4096 MB | 12–16 GB |

Defaults des Installers: **2 vCPU, 2048 MB RAM, 1024 MB Swap, 6 GB Disk**. Wednesday braucht Node.js ≥ 22.13; der Installer nutzt Node 24 LTS (~120 MB) plus `node_modules` (~100 MB) – 6 GB reichen für Code, SQLite und Uploads mit Reserve. Daten liegen in `/opt/wednesday/data` (SQLite `wednesday.db` + `uploads/`), Backups in `/opt/wednesday/backups`.

## Optionen

```
--id, --ctid ID       Container-ID (Default: pvesh nextid / nächste freie)
--cores, --cpu N      vCPUs (Default: 2)
--memory, --ram MB    RAM in MB (Default: 2048)
--swap MB             Swap in MB (Default: 1024)
--rootfs, --disk GB   Disk in GB (Default: 6)
--storage NAME        Rootfs-Storage (Default: automatisch, Thin-Pool mit Reserve zuerst)
--template-storage S  Template-Storage (Default: local)
--bridge BR           Netzwerk-Bridge (Default: vmbr0)
--ip CIDR             Statische IP, z. B. 10.120.1.50/24 (Default: DHCP)
--gateway GW          Gateway für statische IP
--password PW         Root-Passwort des CTs (Default: generiert und in der Zusammenfassung angezeigt)
--sshkey PFAD|URL     Public-Key-Datei oder URL für SSH-Login als root
--privileged          Privileged Container (nicht empfohlen)
--port PORT           HTTP-Port im Container (Default: 4000)
--version TAG|main    Upstream-Ref pinnen (Default: neuestes Release, Fallback v1.0.1)
--public-url URL      PUBLIC_URL setzen (z. B. https://wednesday.example.com), setzt TRUST_PROXY=1
--tz ZONE             Zeitzone (Default: Europe/Berlin)
--setup-code CODE     Eigener Setup-Code (Default: generiert)
--non-interactive     Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
--yes, -y             Rückfragen automatisch mit ja beantworten
--force               Bestehenden Wednesday-Container löschen und neu anlegen
--debug, -x           Bash-Trace (set -x) für vollständige Fehlersuche
--update | --status | --uninstall | --help
```

Umgebungsvariablen für `--non-interactive`: `CTID CPU RAM SWAP DISK STORAGE TEMPLATE_STORAGE BRIDGE STATIC_IP GATEWAY CT_PASSWORD SSHKEY UNPRIV PORT VERSION PUBLIC_URL TZ SETUP_CODE`.

## Nach dem Paste: Schritt für Schritt

1. **Abfragen** (interaktiv): Container-ID, CPU, RAM, Swap, Disk, Unprivileged (Default ja), statische IP optional, HTTP-Port, Root-Passwort (leer = generieren).
2. **Template + Storage**: Debian-13-Template wird passend zur Architektur geladen, Storage nach Reserve-Regel gewählt.
3. **Container**: `pct create` (unprivileged, `nesting=1,keyctl=1`, `onboot=1`), warten auf Start und IPv4.
4. **Installation im CT**: Node 24 (SHA256-geprüft), Git-Tag `v1.0.1`, `npm ci --omit=dev`, `npm run build`, `.env`, `data/`, `backups/`, systemd-Unit.
5. **Verifikation** vom Host: `systemctl is-active wednesday` = `active`, `/api/health` = 200, `/` = 200.
6. **Zusammenfassung** mit URL `http://<CT-IP>:4000/`, **Setup-Link** `http://<CT-IP>:4000/#setup=<CODE>`, Root-Passwort und Update-/Status-/Uninstall-Befehlen.
7. **Erster Start:** Setup-Link öffnen → Admin-Konto (Name, E-Mail, Passwort) anlegen, optional Demo-Daten starten. Der Code steht auch in `/opt/wednesday/.env` als `SETUP_CODE` und im Log (`pct exec <ID> -- journalctl -u wednesday -n 30`). Ohne Admin-Konto kann niemand die Instanz übernehmen, ohne den Code zu kennen.
8. **Danach:** Admin > Branding (Name, Logo, Farben), Admin > Users (Einladungen mit temporärem Passwort – es wird keine E-Mail versendet), Admin > Permissions.

## Update, Status, Deinstall

```bash
# Update auf neuestes Release (Konfiguration/Daten bleiben erhalten)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh?ts=$(date +%s))" -- --update

# Status (Container, Service, IP, Version, Health, Web-UI, Setup-URL)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh?ts=$(date +%s))" -- --status

# Entfernen inkl. Container-Daten (fragt nach; --yes ohne Rückfrage)
CTID=150 bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh?ts=$(date +%s))" -- --uninstall --yes
```

- Ohne `--id`/`CTID` finden `--update`, `--status` und `--uninstall` den Container über den Hostnamen `wednesday`.
- Ein erneuter Installationslauf mit `--id` auf einen bestehenden Wednesday-Container startet automatisch den Update-Modus (bzw. mit `--force --yes` löschen + neu anlegen). Ein fremder Container unter derselben ID wird nicht angefasst.
- Das Update holt den neuesten Release-Tag per `git fetch --depth 1` + `git reset --hard FETCH_HEAD`, lässt **`.env`, `data/` und `backups/` unverändert** (gitignored), baut neu, schreibt die Unit neu und startet den Service neu. Ein gestoppter CT wird vorher gestartet.
- Port-Änderungen an einer bestehenden Installation: `.env` (`PORT=…`) anpassen und `pct exec <ID> -- systemctl restart wednesday` (das Update liest den Port aus `.env` für die Verifikation).

## Konfiguration, HTTPS und Reverse Proxy

Die App liest `/opt/wednesday/.env` (Referenz: `.env.example` im Upstream-Repo). Vom Installer gesetzt: `HOST=0.0.0.0`, `PORT`, `TZ`, `DB_FILE=data/wednesday.db`, `UPLOAD_DIR=data/uploads`, `SETUP_CODE`. Optional aus Upstream:

| Variable | Bedeutung |
|---|---|
| `PUBLIC_URL=https://wednesday.example.com` | Adresse, die Nutzer öffnen (Setup-Link/Log). Setzt der Installer mit `--public-url` und ergänzt `TRUST_PROXY=1`. |
| `TRUST_PROXY=1` | Ein Reverse Proxy davor: Login-Cookie wird `Secure` (bei HTTPS), Fehlversuche pro Besucher. Default ohne Angabe: `loopback`. |
| `COOKIE_SECURE=1` / `0` | Cookie immer/nie `Secure` (Default: automatisch nach `https`). |
| `SETUP_CODE=…` | Code für das erste Admin-Konto. |
| `API_RATE_LIMIT=300` | Requests/Minute pro persönlichem API-Key (MCP). |

**HTTPS ist Pflicht, sobald die Instanz aus dem Internet erreichbar ist** – sonst reisen Passwörter im Klartext. Vorgehen (wie Upstream):

1. Installation mit `--public-url https://wednesday.example.com` (setzt `PUBLIC_URL` + `TRUST_PROXY=1`).
2. Reverse Proxy auf demselben Host oder im LAN davor. Upstream liefert eine `deploy/Caddyfile`; mit nginx `Host`, `X-Forwarded-For`, `X-Forwarded-Proto` weitergeben und `client_max_body_size 25m` setzen.
3. `BIND_ADDRESS` ist bei dieser Nicht-Docker-Installation nicht nötig (`HOST=0.0.0.0` im Container; Zugriff nur über die CT-IP im LAN steuern).

## Offline-Verhalten und PWA-Status

- **Online-only:** Wednesday (Upstream `v1.0.1`) hat **keinen Service Worker** und **kein Web-App-Manifest**. Getestet mit Playwright `set_offline(true)` + Reload: Der Browser landet auf der Fehlerseite (`ERR_INTERNET_DISCONNECTED`) – keine App-Shell, keine Offline-Daten, keine Outbox, keine Synchronisation. (Ein lokaler Cache ist wegen der serverseitigen SQLite-Datenbank und Login-Session auch nicht sinnvoll.)
- **PWA-Bausteine (Upstream, im Live-Check als WARN bestätigt):** Favicon `/brand/mark.svg` und Theme-Branding sind vorhanden; es fehlen Manifest-Link, `apple-touch-icon`, `theme-color`, `apple-mobile-web-app-capable`, `viewport-fit=cover` und Service Worker. `/manifest.webmanifest` und `/sw.js` liefern die SPA-HTML (kein 404, aber auch kein Manifest/SW). „Zum Home-Bildschirm hinzufügen“ funktioniert auf iOS/Android nur als Lesezeichen-Verknüpfung, nicht als installierbare PWA.
- **HTTPS für Handy/Offline:** `http://<CT-IP>:4000` ist kein Secure Context – ein Service Worker wäre dort ohnehin nicht verfügbar. Für Internetzugriff und saubere App-Installation einen HTTPS-Reverse-Proxy (Caddy/nginx, interne CA oder Tailscale) davorsetzen und `--public-url` nutzen. Auch mit HTTPS bleibt es wegen des fehlenden Upstream-Service-Workers online-only; die App funktioniert dann aber als installierte Web-App im Standalone-Fenster.
- **Mobil:** 320–430 px ohne horizontales Scrollen (auch mit geöffnetem Menü); **Upstream-Einschränkungen:** Login-/Setup-Eingaben sind 13 px groß (< 16 px → iOS-Safari zoomt beim Fokussieren automatisch hinein), 15 Bedienelemente sind kleiner als 40 px (u. a. Menü-Button 38×32, Glocke 30×30). Das sind Upstream-UI-Eigenschaften, kein Installer-Fehler.
- **Desktop:** 768/1024/1280/1440/1920 px ohne horizontales Scrollen, Sidebar ab 1024 px sichtbar, `:focus`-Styles und Tab-Fokus vorhanden.

## Backup, Restore, Wartung

```bash
# Backup im laufenden Betrieb (legt backups/<UTC-Zeitstempel>/ mit wednesday.db + uploads/ an)
pct exec <ID> -- bash -c 'cd /opt/wednesday && runuser -u wednesday -- env PATH=/opt/node/bin:/usr/local/bin:/usr/bin:/bin npm run backup'

# Backup vom Container auf den Proxmox-Host holen
pct exec <ID> -- tar -C /opt/wednesday/backups -czf - . > wednesday-backup-$(date +%F).tar.gz

# Logs
pct exec <ID> -- journalctl -u wednesday -f

# Passwort-Reset, wenn kein Admin mehr anmelden kann (E-Mail des Admins einsetzen)
pct exec <ID> -- bash -c 'cd /opt/wednesday && runuser -u wednesday -- env PATH=/opt/node/bin:/usr/local/bin:/usr/bin:/bin npm run reset-password admin@example.com'
```

- **Proxmox-Backup/Snapshot** des CTs regelmäßig einplanen; vor Updates/Änderungen Snapshot anlegen.
- Restore (Upstream-Methode): Service stoppen, Backup-Inhalt nach `/opt/wednesday/data` kopieren, `wednesday.db-wal`/`-shm` entfernen, Besitzer `wednesday:wednesday`, Service starten. Einfacher: Proxmox-Backup des CTs zurückspielen.
- **Daten:** `/opt/wednesday/data/wednesday.db` (SQLite) + `/opt/wednesday/data/uploads/`; Code/Build in `/opt/wednesday` (gehört `wednesday`, damit `npm run build` und `npm run backup` funktionieren); `.env` 0600.

## Stolpersteine

- **Node 22.13+ nötig:** Debian 13 liefert Node 20 – zu alt. Der Installer lädt deshalb Node 24 LTS von nodejs.org (SHA256 gegen `SHASUMS256.txt`) nach `/opt/node`. Kein NodeSource-Repo, keine Fremdquellen.
- **Kein Docker:** Upstream empfiehlt Docker, dokumentiert aber auch den Nicht-Docker-Betrieb mit systemd (Node + SQLite). Der Installer folgt dem systemd-Weg; Daten liegen direkt in `/opt/wednesday/data` statt in einem Docker-Volume.
- **Release-Tag statt `main`:** Standard ist der neueste GitHub-Release-Tag (aktuell `v1.0.1`, identisch mit `main`), damit ein Installer-Lauf reproduzierbar bleibt. Mit `--version main` oder einem anderen Tag lässt sich das umstellen.
- **Erster Admin braucht den Setup-Code:** Der Code wird beim Installieren generiert und in der Zusammenfassung angezeigt; er steht in `/opt/wednesday/.env`. Ohne Code kein Setup (Schutz vor fremder Übernahme im LAN).
- **Einladungen ohne E-Mail:** Upstream versendet keine Mails; temporäre Passwörter werden in Admin > Users erzeugt und manuell weitergegeben.
- **DHCP-IP kann sich ändern:** Für stabile Setup-/Client-Links `--ip`/`--gateway` nutzen oder beim Update/Reverse-Proxy die IP berücksichtigen.
- **Kein HTTPS ab Werk:** Standardzugang ist `http://<CT-IP>:4000` im LAN. Nicht direkt ins Internet stellen; Reverse Proxy mit TLS davor.
- **Backups nicht vergessen:** `/opt/wednesday/backups` und die SQLite-Datei liegen im 6-GB-Rootfs des CTs; Proxmox-Backup/Snapshot einplanen.
- **Lizenz:** Wednesday ist **AGPL-3.0-only** (Upstream). Wer die App verändert und über ein Netzwerk bereitstellt, muss den geänderten Quellcode unter derselben Lizenz anbieten. Schriftart Montserrat: OFL.
- **MCP/API-Keys:** KI-Agenten (Claude Code/Desktop u. a.) arbeiten über MCP mit persönlichen API-Keys (siehe `docs/MCP.md` im Upstream-Repo; `API_RATE_LIMIT` in `.env`).

## Sicherheit

- Vor der Installation auf einem produktiven Proxmox-Host ein **Backup/Snapshot** der bestehenden CTs/VMs bzw. der PVE-Konfiguration anlegen.
- Der Installer legt nur einen neuen unprivilegierten Container an und löscht ausschließlich mit `--uninstall` (Rückfrage oder `--yes`) bzw. `--force --yes` den Container `wednesday`.
- Root-Passwort des CTs nach dem ersten Login ändern; Setup-Code geheim halten; Admin-Passwort sicher speichern.
- Port 4000 nur im LAN erreichbar lassen (VLAN/Firewall); für Internetbetrieb HTTPS-Reverse-Proxy davor.
- Upstream-Daten verlassen den Server nicht (einzige optionale externe Anfrage: EZB-Wechselkurs bei USD-Beträgen).

## Tests

- `bash -n install/wednesday.sh install/wednesday-inner.sh`: syntaktisch sauber; `shellcheck -S warning`: clean.
- **Host-Mock-Harness** (`bash harness/run.sh`): **235/235 Assertions grün** – Storage-Parsing (PVE-9-KiB, Bytes, inaktiv, Thin-Reserve, Fallback, alles voll), Template-Arch-Filter (`amd64`/`arm64`, Debian-12-Fallback), CT-ID-Kollision mit VM, Auto-NextID, Idempotenz/Update/`--force` (inkl. hängender Stop → Abbruch vor destroy), gestoppter CT, alle One-Liner-Formen (mit/ohne `--`, `$0`-Fallback, überzähliges Anführungszeichen), Version-API/`ls-remote`-Fallback/Pin, `INNER_SHA256`-Schutz gegen CDN-Lag, Status, Uninstall-Schutz, Validierungen, Fehlerketten/Diagnose, Remote-Download des Inner-Skripts, interaktive Installation.
- **Inner-Mock-Harness** (`bash harness/inner_test.sh`): **151/151 Assertions grün** – frischer Install (apt, Node-Download + echte SHA256-Prüfung, git clone mit Tag, npm ci/build, `.env`-Inhalt + Rechte 600, systemd-Unit-Inhalt), PUBLIC_URL/Port, Setup-Code-Generierung, Node bereits vorhanden/zu alt/arm64/SHA-Mismatch, Update erhält `.env`/SQLite/Uploads/Backups (Hash-Vergleich), Git-/npm-/Build-/Service-Fehler, Netzwerk-/apt-Fehler, Skeleton-Toleranz, Eingabe-Validierung.
- **UI-/PWA-/Offline-Check** (`python3 harness/ui_check.py …`): **38 bestanden, 0 fehlgeschlagen, 16 Warnungen** (alle Upstream-Einschränkungen: fehlendes Manifest/SW, 13-px-Inputs, kleine Touch-Ziele).

### Live-Test auf ProxSmartHome (veröffentlichter GitHub-One-Liner)

- **Datum:** 2026-12-27
- **Host:** ProxSmartHome (`root@10.120.1.11`), PVE `pve-manager/9.1.1/42db4a6cf33dac83`, Kernel `6.17.2-2-pve`
- **Getesteter Stand:** Commit `ace439b` (Installer-Skripte; danach nur README/Doku und `.gitignore`, keine Logikänderung)
- **Storage-Hinweis:** Auf dem Host waren `local` nur ~3,6 GB frei und der Thin-Pool bei ~93 % (Reserve-Regel). Der erste Lauf des veröffentlichten One-Liners **ohne** `--storage` brach daher korrekt mit Exit 1 ab („Kein Storage hat genug freien Platz für 6 GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)“). Die Live-Installation lief danach explizit mit `--storage local-lvm --disk 6` (Thin-Volume; real belegt der CT nur ~1–2 GB). Die automatische Storage-Wahl selbst ist im Mock-Harness abgedeckt.
- **Getesteter Befehl:**
  ```bash
  bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/WednesdayServer/main/install/wednesday.sh?ts=$(date +%s))" -- \
    --non-interactive --id 132 --storage local-lvm --disk 6
  ```
- **Erstinstallation:** Exit 0 (zuvor wurde `--force --yes` gegen einen unvollständigen Vorlauf live getestet: CT gestoppt, `pct destroy --purge`, sauber neu angelegt). Template `local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst`; Container **132** `wednesday`: unprivileged, `features: nesting=1,keyctl=1`, `onboot: 1`, 2 vCPU, 2048 MB RAM, 1024 MB Swap, `rootfs: local-lvm:vm-132-disk-0,size=6G`; DHCP → **10.120.1.140**, Port 4000. Node **v24.24.0** (SHA256 geprüft), App **v1.0.1** (Tag `63842cd`), `npm ci --omit=dev` (71 Pakete) + Build (`public/app.js` 200,4 KB, `public/wednesday-mcp.mjs` 12,9 KB), `GET /api/health` = 200 `{"ok":true,"schema":3}`, `GET /` = 200, `.env` 600 `wednesday:wednesday`, `ProtectSystem=strict` aktiv, `NRestarts=0`.
- **Setup/Login (Playwright):** Setup-Link `#setup=…` → Code aus Hash übernommen → Admin-Konto mit Demo-Inhalten angelegt; Login danach 200; keine JS-Fehler (erwartete `/api/me`-401 vor Login ausgenommen), keine 404-Assets.
- **Reboot-Test:** `pct reboot 132` um 23:54:24 → nach ~4 s wieder `active`; `/api/health` 200, `/` 200, IP unverändert `10.120.1.140`, `onboot: 1`; `.env`-SHA256 identisch; SQLite-Daten erhalten (Login 200, 10 „today“-Einträge).
- **Update-Test:** veröffentlichter One-Liner mit `CTID=132 … -- --update` → **Exit 0**; `git fetch --depth 1 origin v1.0.1` + `reset --hard FETCH_HEAD`, `npm ci --omit=dev` + Build (200,4 KB), Unit neu geschrieben, Service neu gestartet, Node-Download übersprungen (v24.24.0 erkannt). **Daten erhalten:** `.env`-SHA256 vorher/nachher identisch (`5c5fee87…`), SQLite 204.800 Bytes, 6 Workspaces / 22 Boards / 1 User / 10 „today“-Einträge, Setup `"setup":false`, Login 200, Backup `backups/2026-12-27T22-56-47/` vorhanden.
- **Status-Test:** veröffentlichter One-Liner mit `CTID=132 … -- --status` → **Exit 0**; `Zustand: running`, `Service: active (wednesday)`, `Version: v1.0.1`, `Health: 200`, `Web-UI: 200`, Setup-URL.
- **Backup-Test:** README-Kommando (`npm run backup` als Dienstuser) → `backups/2026-12-27T22-56-47/wednesday.db`.
- **UI-Check (Chromium gegen Live-Instanz):** **38 bestanden, 0 fehlgeschlagen, 16 Warnungen**.
  - **Desktop:** 768/1024/1280/1440/1920 px ohne horizontales Scrollen, Sidebar ab 1024 px sichtbar, `:focus`-Styles vorhanden, Tab-Fokus aktiv; Board „1001 | Example Bakery | Website refresh“ (Kanban), „My work“ und Profil rendern.
  - **Mobile:** 320/360/375/390/414/430 px (iPhone-UA, Touch, DPR 3) ohne horizontales Scrollen; Menü offen bei 390 px ebenfalls ohne Überlauf.
  - **PWA/Offline:** siehe Abschnitt „Offline-Verhalten und PWA-Status“ – Manifest/SW fehlen (Upstream), online-only bestätigt (`set_offline` + Reload → Browser-Fehlerseite), keine Cache-Storage-Einträge.
  - **Screenshots visuell geprüft** (320, 390, 768, 1440 px): `docs/preview.png` (1440×900, echtes Kanban-Board der Live-Instanz) und `docs/preview-mobile.png` (390×844, „My work“) liegen im Repo und sind oben eingebunden.
- **Nicht live getestet:** `--uninstall` (nur im Mock-Harness; CT 132 bleibt als Live-Instanz stehen) und HTTPS-Reverse-Proxy (`--public-url` nur im Harness). Der Demo-Admin (`admin@example.local`) und die Demo-Daten stehen nur in der Test-Instanz; das Passwort wird hier nicht veröffentlicht und kann per `npm run reset-password admin@example.local` zurückgesetzt werden.

## Lizenz

- Installer-Skripte und Doku: **MIT** (siehe `LICENSE`).
- Wednesday selbst: **AGPL-3.0-only** – [InaGavazova/wednesday](https://github.com/InaGavazova/wednesday). Die gebündelte Schrift Montserrat steht unter der SIL Open Font License.
