# 🎨 OpenPencil – Proxmox VE Installer

Ein-Klick-Installer (LXC, Community-Scripts-Stil) für **OpenPencil** – den quelloffenen, KI-nativen Design-Editor und Figma-Ersatz ([open-pencil/open-pencil](https://github.com/open-pencil/open-pencil), MIT; Cloud-Paket Apache-2.0, 11,8k ★, Release `v0.19.0`). Der Installer richtet den selbsthostbaren Betreiber-Teil **OpenPencil Cloud** ein: Editor im Browser, Konten mit Freigabe, Workspaces, Dokument-Revisionen in S3-kompatiblem Speicher, Teilen/Links, Live-Zusammenarbeit (WebRTC-Relay), Admin-Konsole.

Der Stack läuft als **Docker-Compose-Stack** aus sechs Containern: `ghcr.io/open-pencil/cloud:<version>` (Node 22+, liefert API, Editor, Portal und Kollaborations-Relay; migriert die DB beim Start), PostgreSQL 17, SeaweedFS 4.41 (S3), Mailpit (Mailfänger mit Web-UI auf 8025), aws-cli (legt den Bucket an) und **Caddy 2** als TLS-Proxy für **443** (Editor/Portal) und **8333** (S3-Endpoint) mit einem selbstsignierten Zertifikat aus lokaler CA (CA liegt unter `/opt/openpencil/tls/ca.crt`).

> **Warum HTTPS (auch im LAN)?** Der OpenPencil-Editor verbindet sich nur mit HTTPS-Servern (oder `localhost`) und braucht den Secure Context (`crypto.randomUUID`, Presigned-Uploads zu SeaweedFS). Ohne TLS blieben Editor und Cloud-Speicher kaputt (nur Portal/Login funktionierten über HTTP). Der Installer liefert deshalb HTTPS auf 443/8333 mit; die Zertifikatswarnung wird pro Browser einmal für beide Ports akzeptiert (oder die CA importiert).

![Vorschaubild der Web-UI von OpenPencil](docs/preview.png)

<details>
<summary>Mobile Ansicht (390 × 844)</summary>

![Mobile Ansicht von OpenPencil](docs/preview-mobile.png)

</details>

## Installation (One-Liner)

Auf dem **Proxmox-VE-Host als root** (Proxmox-Shell oder `sudo -i`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh)"
```

Mit Optionen (direkt hinter dem schließenden Anführungszeichen oder mit `--`):

```bash
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh)" -- --non-interactive --id 150
```

**Was das Script tut:** Community-Check (kein offizielles Script) → prüft Storage/Template → legt einen unprivilegierten Debian-13-LXC (Fallback Debian 12, Hostname `openpencil`, `nesting=1,keyctl=1`, `onboot=1`) an → installiert Docker CE aus dem offiziellen Debian-Repo (Pakete per `dpkg -s`/`apt-get check` verifiziert) → erzeugt lokale CA + Server-Zertifikat (SAN = CT-IP und `openpencil`) → schreibt nach `/opt/openpencil`: `docker-compose.yml`, `Caddyfile`, `openpencil-cloud.toml`, `seaweedfs/s3.json`, `.env` (Rechte `600`, generierte Secrets: `BETTER_AUTH_SECRET`, `POSTGRES_PASSWORD`, S3-Keys) → lädt die Images (App-Version gepinnt auf das letzte stabile GitHub-Release, Fallback `0.19.0`) → systemd-Unit `openpencil.service` (oneshot, `RemainAfterExit`, `docker compose up -d`) → Helfer `openpencil-admin`, `openpencil-backup` → Verifikation: `systemctl is-active`, `GET /ready` = 200, Oberfläche 200, PWA-Manifest 200, S3-Endpoint antwortet (403 ohne Signatur).

### Ressourcen

| Lastprofil | vCPU | RAM | Disk | Hinweis |
|---|---|---|---|---|
| Standard (empfohlen) | 2 | 4096 MB | 16 GB | 5 Images (~1,3 GB Download) + Debian/Docker (~2,5 GB), Dokumente wachsen im 10-GB-Fall nur mit Nutzung |
| Knapp | 2 | 2048 MB | 12 GB | kleine Teams, wenige Dokumente; PostgreSQL + Node teilen sich 2 GB |
| Viel | 4 | 8192 MB | 32 GB+ | viele Dokumente/große Dateien, Collaboration mit vielen Teilnehmern |

Default: **2 vCPU, 4096 MB RAM, 2048 MB Swap, 16 GB Disk**, unprivileged, `onboot: 1`, DHCP auf `vmbr0`. Ports: **443/tcp** (HTTPS Editor/Portal), **8333/tcp** (HTTPS S3-Endpoint, nur LAN), **8025/tcp** (Mailpit-UI, nur LAN). Storage: automatisch (Thin-Pool zuerst, aber nur mit 25 %/min. 5 GB Reserve; sonst `dir`/`lvm` mit genug Platz; sonst Abbruch vor `pct create`).

### Optionen

| Option | Bedeutung | Default |
|---|---|---|
| `--id ID` | Container-ID | `pvesh get /cluster/nextid` (CT- und VM-IDs beachtet) |
| `--storage NAME` | Storage für rootfs | automatisch (Thin-Pool mit Reserve zuerst) |
| `--template-storage S` | Template-Storage | `local` |
| `--disk GB` | Root-Disk | `16` |
| `--cores N` | vCPUs | `2` |
| `--memory MB` | RAM | `4096` |
| `--swap MB` | Swap | `2048` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--ip CIDR` / `--gateway IP` | statische IP statt DHCP | `dhcp` |
| `--ct-password PW` | Root-Passwort des CT (mind. 12 Zeichen) | automatisch generiert |
| `--privileged` | privilegierten CT statt unprivileged | unprivileged |
| `--enrollment MODE` | Konto-Freigabe: `approval` (Admin gibt frei), `open`, `closed` | `approval` |
| `--public-url URL` | externe Adresse des Servers (z. B. eigener Reverse Proxy) | `https://<CT-IP>` |
| `--smtp-host HOST` + `--smtp-from ADRESSE` | eigener SMTP-Versand statt Mailpit | Mailpit |
| `--smtp-port PORT` | SMTP-Port | `587` |
| `--smtp-user USER` / `--smtp-password PW` | SMTP-Login (optional) | – |
| `--smtp-secure` | implizites TLS (meist Port 465); sonst STARTTLS | aus |
| `--version TAG` | App-Image-Tag (z. B. `0.19.0`) | letztes stabiles GitHub-Release, Fallback `0.19.0` |
| `--update` | Image/Stack aktualisieren, Konfiguration/Daten erhalten | – |
| `--status` | CT, Dienst, HTTPS-Health, Version, URLs anzeigen | – |
| `--uninstall [--yes]` | Container inkl. Volumes löschen (`--purge`) | – |
| `--force` | bestehenden eigenen CT löschen + neu installieren (braucht `--yes` bzw. Rückfrage) | – |
| `--non-interactive` | keine Rückfragen (Defaults / Env-Vars) | – |
| `--debug` | Bash-Trace (`set -x`) | – |

Umgebungsvariablen: `CTID CPU RAM MEMORY DISK SWAP STORAGE TEMPLATE_STORAGE BRIDGE UNPRIV STATIC_IP GATEWAY CT_PASSWORD ENROLLMENT PUBLIC_URL SMTP_HOST SMTP_PORT SMTP_USER SMTP_PASSWORD SMTP_FROM SMTP_SECURE APP_VERSION`.

## Erstes Konto & Admin

1. Im Browser `https://<CT-IP>/` öffnen, Zertifikatswarnung akzeptieren (Port 443), **Create an account** → Name, E-Mail, Passwort (≥ 8 Zeichen).
2. Bestätigungsmail öffnen: **Mailpit** unter `http://<CT-IP>:8025/` (fängt alle Mails lokal ab, kein Login) → Link anklicken.
3. Bei `enrollment = approval` (Default): Konto freigeben und nach dem ersten Login zum Deployment-Admin machen (auf dem Proxmox-Host):
   ```bash
   pct exec <CTID> -- /usr/local/bin/openpencil-admin approve DEINE@MAIL.DE
   pct exec <CTID> -- /usr/local/bin/openpencil-admin grant DEINE@MAIL.DE
   ```
   Bei `enrollment = open` entfällt `approve`. Der volle Pfad ist nötig, weil `pct exec` `/usr/local/bin` nicht im PATH hat.
4. Danach erscheint unter `https://<CT-IP>/admin` die Admin-Konsole (Übersicht, Zugriffsanfragen, Dokumente, Personen, E-Mail-Versand, Aktivität).

Weitere Konten: Einladen/Registrieren, bei `approval` über die Konsole freigeben oder per `openpencil-admin approve`. `local_editor = true` (Default) lässt Besucher den Editor auch ohne Konto nutzen (Dateien bleiben dann lokal im Browser).

## HTTPS, Zertifikat & PWA

- **Editor/Portal:** `https://<CT-IP>/` (Caddy → openpencil:8787). **S3-Uploads:** `https://<CT-IP>:8333/` (Caddy → SeaweedFS; Browser laden Presigned-URLs direkt dorthin, deshalb derselbe Zertifikatshost).
- **Zertifikat:** selbstsignierte lokale CA (`/opt/openpencil/tls/ca.crt`) + Server-Zertifikat (SAN `IP:<CT-IP>`, `DNS:openpencil`, 10 Jahre). Beim ersten Aufruf im Browser die Warnung für **443** und **8333** akzeptieren (Chrome merkt sich das pro Host/Port). Sauberer: CA einmal im Betriebssystem/Browser importieren (Firefox: Zertifikate → Importieren; Chrome unter Linux nutzt den NSS-Store, Windows/macOS Systemstore) – danach keine Warnungen und Service-Worker/PWA nutzbar.
- **PWA-Bausteine (vom Upstream ausgeliefert):** `/manifest.webmanifest` (Name `OpenPencil`, `display: standalone`, Icons 192/512/maskable 512), `/apple-touch-icon.png` (180×180), `viewport-fit=cover`, `theme-color`, `/sw.js` (Workbox-Precache). Geprüft: alle 200.
- **Service Worker / Installation:** Chromium verweigert die SW-Registrierung bei einem nicht vertrauenswürdigen Zertifikat (`SSL certificate error`). Mit importierter CA (Zertifikat vertrauenswürdig) bzw. bei gültigem Let's-Encrypt-Zertifikat eines Reverse-Proxys registriert der SW (manuell verifiziert; `register('/sw.js')` → OK mit ignorierten Zertifikatsfehlern). Die Cloud-App registriert den SW im Cloud-Build nicht automatisch – Upstream-Verhalten.
- **Offline:** online-only. Der Editor ist ein Cloud-/Server-Client; ohne Verbindung gibt es keine Dokumente und keine Offline-Schreibfunktion (kein lokaler Cache der Cloud-Daten). Das Manifest liefert nur die App-Hülle; die bisherige App-Shell bleibt nach SW-Installation gecacht, Dokumente kommen immer vom Server. Für Offline-Entwürfe lokal im Browser speichern („Use without an account“ legt Dateien auf dem Gerät ab).
- **Eigenes Zertifikat / Reverse Proxy:** `--public-url https://design.example.de` setzt die öffentliche Adresse (Links, Einladungen). Der S3-Endpoint bleibt `https://<CT-IP>:8333` – soll auch er über einen Proxy laufen, in `/opt/openpencil/openpencil-cloud.toml` `[object_storage] endpoint` anpassen und im Proxy WebSockets (`/api/collaboration/relay`) sowie `PUT`/`GET` mit `Range` für die Editor-Origin erlauben.

## Update / Status / Deinstall

```bash
# Update über denselben veröffentlichten One-Liner (neuestes stabiles Release; .env, Secrets, TOML-Anpassungen und Volumes bleiben)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh)" -- --update --id <CTID>

# SMTP nachrüsten
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh)" -- --update --id <CTID> \
  --smtp-host smtp.example.de --smtp-port 587 --smtp-user USER --smtp-password PW \
  --smtp-from "OpenPencil <design@example.de>"

# Status
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh)" -- --status --id <CTID>

# Entfernen (inkl. PostgreSQL- und SeaweedFS-Volume = weg; vorher Backup/Snapshot!)
bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenPencil-Proxmox/main/install/openpencil.sh)" -- --uninstall --id <CTID> --yes
```

Das Update sichert `.env`, `docker-compose.yml` und `openpencil-cloud.toml` als `.bak`, übernimmt die neue Image-Version in `.env`, erhält Secrets/Volumes und eigene TOML-Anpassungen (Branding, Legal, OAuth …), zieht bei IP-Wechsel `public_url` und S3-Endpoint nach (nur IP-basierte URLs; eigene Domains bleiben), erneuert das TLS-Zertifikat bei IP-/Hostname-Wechsel und startet `openpencil.service` neu. Rollback: `.bak`-Datei zurückspielen, `systemctl restart openpencil`.

## Backup & Restore

Datenbank und Objektspeicher gehören zusammen (Revisionen referenzieren S3-Objekte). Helfer im Container:

```bash
pct exec <CTID> -- /usr/local/bin/openpencil-backup
# → /root/openpencil-backups/<Zeitstempel>/database.dump (pg_dump -Fc) + storage.tar.gz (SeaweedFS-Volume)
```

Auf den Host kopieren (z. B. `pct exec <CTID> -- tar cf - /root/openpencil-backups | tar xf - -C /root/backups/`). **Restore-Test/Restore:**

```bash
pct exec <CTID> -- bash -c 'cd /opt/openpencil
  B=/root/openpencil-backups/<Zeitstempel>
  docker compose stop openpencil caddy
  docker compose exec -T postgres pg_restore -U openpencil -d openpencil --clean --if-exists < "$B/database.dump"
  docker run --rm -v openpencil-storage:/data -v "$B":/backup:ro postgres:17-alpine sh -c "rm -rf /data/* && tar xzf /backup/storage.tar.gz -C /data"
  docker compose up -d'
```

Backup-Restore ist nur mit gestoppten Schreibzugriffen konsistent (kurzer Wartungsfenster-Restart).

## Produktiv nutzen – Schritt für Schritt

1. **Vorbereiten:** Snapshot/Backup der bestehenden CTs/VMs bzw. PVE-Konfiguration; freien Storage mit Reserve prüfen (`pvesm status`), ggf. Platz schaffen oder `--storage`/`--disk` explizit setzen (bei fast vollem Pool greift die 25-%-Reserve-Regel und der Installer bricht ab).
2. **Installieren:** One-Liner oben; bei Bedarf `--id`, `--enrollment`, `--ip/--gateway` (statische IP empfohlen, damit `public_url` stabil bleibt), `--ct-password`.
3. **Erster Login:** URL/Ports/CTID aus der Summary notieren; Zertifikatswarnung akzeptieren (443 + 8333) oder CA importieren; Konto registrieren, Mail über Mailpit bestätigen, `approve`/`grant` wie oben.
4. **E-Mail:** Ohne eigenen SMTP landen alle Mails (Bestätigungen, Einladungen, Passwort-Reset) nur im Mailpit. Für echten Versand `--update --smtp-host … --smtp-from …` (STARTTLS auf 587; `--smtp-secure` für 465). Mailpit danach im LAN belassen oder per Firewall schließen.
5. **Netzwerk/Firewall:** 443 und 8333 nur im LAN erreichbar lassen; 8333 (S3) wird direkt vom Browser angesprochen und darf nicht per Proxy-Pfad verbogen werden. Kein Port ins Internet freigeben; für Fernzugriff VPN/Tailscale oder Reverse Proxy mit echtem Zertifikat + `--public-url`.
6. **Konfigurieren:** `/opt/openpencil/openpencil-cloud.toml` liegt im CT (Rechte 644). Häufige Anpassungen: `[deployment.branding]` (Name/Logo/Hilfe-Link), `[legal]` (Terms-/Privacy-URLs, Mindestalter, Abuse-Adresse), `[authentication.enrollment] mode`, `[oauth] enabled = true` (MCP/Apps), `[community] workspace = "…"` (öffentliche Galerie; vorher `trusted_proxies` setzen), `[error_tracking]` (standardmäßig aus). Nach Änderungen: `pct exec <CTID> -- systemctl restart openpencil`.
7. **Backup & Restore-Test:** `openpencil-backup` ausführen, Dateien vom CT wegsichern, einmal in eine Test-Instanz/den laufenden Stack zurückspielen (Schritte oben) und Login/Dokument prüfen.
8. **Updates:** `--update` monatlich oder bei neuen Releases; vorher Backup. Danach Login + Dokument öffnen prüfen.
9. **Monitoring/Reboot:** `--status` prüfen; `pct reboot <CTID>` → nach ~30–60 s ist `/ready` wieder 200 (onboot=1). Logs: `pct exec <CTID> -- journalctl -u openpencil -n 100`, `cd /opt/openpencil && docker compose logs --tail 100`.
10. **Sicherheit:** `.env`/`smtp.env` (600) und `tls/server.key` schützen; CT-Root-Passwort ändern (`pct exec <CTID> -- passwd`); Mailpit und S3-Port nur LAN; keine Fremd-Tracker/Analytics im Stack (SeaweedFS-Telemetrie mit `-telemetry=false` aus, OpenPencil-Error-Tracking nicht konfiguriert).
11. **Deinstallation:** vorher Backup; `--uninstall --id <CTID> --yes` entfernt CT inkl. Datenvolumes; Snapshots/Backups auf dem Host separat löschen.
12. **Rechtliches:** siehe unten.

## Bekannte Stolpersteine

| Thema | Problem | Lösung |
|---|---|---|
| Editor über HTTP | `normalizeCloudServerURL` erlaubt HTTP nur für `localhost`; `crypto.randomUUID` fehlt im Secure Context → Editor öffnet keine Cloud-Verbindung/Dokumente | Installer liefert HTTPS (Caddy 443/8333); URL `https://<CT-IP>/` verwenden |
| Zertifikatswarnung | selbstsigniert, pro Origin (443 und 8333) | Warnung akzeptieren oder `/opt/openpencil/tls/ca.crt` importieren |
| PWA/Service Worker | Chromium blockt SW bei ungültigem Zertifikat; Cloud-Build registriert SW nicht automatisch | CA importieren / echtes Zertifikat; Manifest/Icons/App-Shell funktionieren trotzdem |
| S3-Uploads | Presigned-URLs zeigen auf `https://<CT-IP>:8333`; HTTP-Endpoint würde als Mixed Content geblockt | Endpoint in Ruhe lassen; bei Umzug in TOML + Caddy anpassen, CORS erlaubt Origin `*` (SeaweedFS-Default) |
| SMTP-Anmeldung | leere `OPENPENCIL_CLOUD_SMTP_USER/PASSWORD`-Env bricht die Config-Validierung | Installer schreibt `smtp.env` nur bei gesetzten Werten |
| Mailpit | kein Login, zeigt alle Mails | nur LAN; für echten Betrieb SMTP konfigurieren |
| Fast voller Storage | 25 %/min. 5 GB Reserve-Regel bricht ab | aufräumen oder `--storage <name> --disk <GB>` explizit (Installer warnt bei Reserve-Verletzung) |
| IP-Wechsel (DHCP) | `public_url`/S3-Endpoint sind IP-basiert | statische IP (`--ip/--gateway`) oder `--update` zieht IP-Formen nach; eigene Domain per `--public-url` bleibt |
| TOML nach Update | eigene Anpassungen bleiben erhalten; nur IP-Formen/Enrollment/SMTP-Flags werden gepatcht | Änderungen direkt in der TOML sind ok; Backup `.bak` liegt daneben |
| `pct exec` PATH | `/usr/local/bin` fehlt im PATH | `pct exec <CTID> -- /usr/local/bin/openpencil-admin …` |
| Standalone-Admin | kein `create user` in der CLI | Konto in der UI registrieren, Mail bestätigen, dann `approve`/`grant` |
| SeaweedFS-Telemetrie | sendet sonst alle 24 h anonyme Cluster-Statistiken | im Compose mit `-telemetry=false` abgeschaltet |

## Sicherheitshinweis

Vor der Installation Snapshot/Backup der bestehenden CTs/VMs bzw. der PVE-Konfiguration anlegen. Der Installer legt einen unprivilegierten Container an (empfohlen), öffnet nur 443/8333/8025 im LAN, erzeugt alle Secrets zufällig (`.env` 600, `smtp.env` 600) und nutzt keine festen Passwörter. Kein Port ins Internet freigeben; für öffentlichen Betrieb Reverse Proxy mit gültigem TLS, Firewall, Backups und Datenschutzerklärung (die Admin-Konsole zeigt Admins Dokument-Thumbnails und erlaubt Downloads – in die Datenschutzerklärung aufnehmen).

## Live-Nachweis

Getestet am **2026-12-30** auf **ProxSmartHome** (Proxmox VE 9.1.1, Kernel 6.17.2-2-pve) über den **veröffentlichten GitHub-One-Liner** (`main`, Installer-Commit `223be86`; Host war während des Tests stark ausgelastet, Load ~35):

- **Community-Check:** `community-scripts/ProxmoxVE` `ct/` ohne Treffer für `open-pencil`/`pencil`/`figma`/`penpot` (Geprüft 30.12.2026).
- **Frischinstallation:** `--non-interactive --force --yes --id 127 --storage local-lvm --disk 8` → **Exit 0** (Log `/root/openpencil-install-fresh-2026-12-30-184952.log`). CT **127** `openpencil`, **2 vCPU / 4096 MB RAM / 8 GB Disk** auf `local-lvm` (explizit gewählt + Warnung zur Reserve-Regel, weil `local-lvm` 94 % voll war), unprivileged, `nesting=1,keyctl=1`, `onboot: 1`, DHCP **10.120.1.199** (IP wechselte in den Testläufen `.238` → `.202` → `.199`; `--update` zieht IP-basierte URLs und das Zertifikat nach). Installations-Checks: `systemctl is-active openpencil` = active, `https://10.120.1.199/ready` = 200, `/` = 200, `/manifest.webmanifest` = 200, `https://10.120.1.199:8333/` = 403 (S3 ohne Signatur).
- **Update:** `--update --id 127` → **Exit 0**, „Version: 0.19.0 → 0.19.0", TOML-Hash unverändert, Secret-Hash (DB-PW, BETTER_AUTH_SECRET, S3-Keys) unverändert, Dokument weiterhin in der DB; auf der vorherigen Instanz zusätzlich die HTTP→HTTPS-Migration (0.19.0) und Update mit `.bak`-Dateien geprüft.
- **Reboot:** `pct reboot 127` → `/ready` 200 nach **34 s**, `onboot=1`, Dienst `active`, `/manifest.webmanifest` 200, `document`-Count in PostgreSQL = 1; Dokument danach in frischem Browser-Kontext aus S3 geladen (GET 200/206, Canvas gerendert).
- **Funktionstest (Playwright):** Registrierung (`admin@example.test`, fiktiv) → Bestätigungsmail in Mailpit → Link geklickt → `/account/pending` („request is with an administrator") → `pct exec 127 -- /usr/local/bin/openpencil-admin approve admin@example.test` → Login → Workspace „Design's workspace" (0 B of 1.0 TB) → `openpencil-admin grant admin@example.test` → Admin-Konsole `/admin` (Übersicht 1 Konto, 1 Workspace, 1 Dokument); neues Design erstellt, Presigned-**PUT 200** an `https://10.120.1.199:8333/openpencil/documents/…` (Dokument + Bild), Dokument in neuem Browser-Kontext über `/documents/<id>` aus S3 geladen (GET 200/206, 3 Canvas-Elemente); auch nach Reboot + Update erneut geladen.
- **Backup/Restore:** `openpencil-backup` → `/root/openpencil-backups/20261230-191522/{database.dump (124 KB), storage.tar.gz (114 KB, 68 Einträge: SeaweedFS-Volume + Filer)}`; `pg_restore --list` = 296 TOC-Einträge; Restore in Scratch-DB `restoretest`: `select count(*) from document` = 1 (wie Original), Scratch-DB danach gelöscht.
- **UI/PWA-Check (`harness/ui_check.py`):** **146 grün, 0 Probleme, 138 Upstream-Hinweise** (Inputs 14 px im Portal / 11 px im Editor < 16 px, Touch-Ziele 16–28 px – Upstream-UI). Mobile 320/360/375/390/414/430 px, Desktop 768/1024/1280/1440/1920 px auf `/welcome`, `/auth/sign-in`, `/auth/sign-up`, `/`, `/documents/<id>`, `/admin`: kein horizontaler Overflow, `scrollX` bleibt 0, keine Überläufer, Konsole ohne unerwartete Fehler. PWA: Manifest-Felder (Name, `standalone`, Icons 192/512/maskable), `apple-touch-icon.png` 180×180, `/sw.js` = 200. Service Worker: selbstsigniertes Zertifikat → Chromium `SecurityError: SSL certificate error`; mit ignorierten Zertifikatsfehlern (= vertrauenswürdiges Zertifikat) registriert `serviceWorker.register('/sw.js')` erfolgreich. Offline: online-only (keine Offline-Dokumente).
- **Vorschaubilder:** `docs/preview.png` (1440×900) und `docs/preview-mobile.png` (390×844) aus der laufenden Instanz (Editor mit Demo-Design „Untitled", 200 % Zoom), fiktive Daten.
- **Mock-Harness:** `bash harness/run.sh` → **325/325 Assertions grün** (inkl. One-Liner-Formen, Storage-Parsing, Update/Status/Uninstall, Fehlerkette, IP-Wechsel, TLS-Neuerzeugung, Sync eingebettete Vorlagen == `deploy/`); `bash -n` + `shellcheck -S warning` sauber.
- **Im Live-Test gefundene und behobene Fehler:** leere `OPENPENCIL_CLOUD_SMTP_USER/PASSWORD`-Env brach die Config-Validierung (→ optionale `smtp.env`); Editor/Cloud verlangen HTTPS + Secure Context (→ Caddy 443/8333 + lokale CA, `NODE_EXTRA_CA_CERTS` für `/ready`); `/` liefert ohne `Accept: text/html` 404 (→ Header im Check); `pct stop --timeout` existiert nicht (→ `ct_stop_hard`); SeaweedFS-Flag heißt `-master.telemetry=false`.
- **Nicht live getestet:** `--uninstall --yes` auf dem Host (destruktiv; im Harness getestet), `--smtp-*` gegen einen echten Mailserver, vollständiger S3-Restore (nur Dump-Validierung + DB-Restore in Scratch-DB).

## Rechtliches

- **Dieser Installer:** MIT-Lizenz, siehe [LICENSE](LICENSE). Keine Affilierung mit dem OpenPencil-Projekt.
- **Upstream:** [open-pencil/open-pencil](https://github.com/open-pencil/open-pencil) – Editor/Repository unter MIT (Copyright 2026 Danila Poyarkov and OpenPencil contributors); OpenPencil Cloud (`packages/cloud` und die ausgelieferten Cloud-Seiten) unter Apache License 2.0. `deploy/docker-compose.yml` und `deploy/openpencil-cloud.toml.tpl` sind von `packages/cloud/deploy/` abgeleitet (Apache-2.0) und entsprechend gekennzeichnet.
- **Drittkomponenten (Container-Images):** `ghcr.io/open-pencil/cloud` (Apache-2.0), PostgreSQL 17 (PostgreSQL License), SeaweedFS 4.41 (Apache-2.0), Caddy 2.10 (Apache-2.0), Mailpit (MIT), amazon/aws-cli (Apache-2.0), Docker CE (Apache-2.0), Debian 13 (diverse freie Lizenzen). Lizenzen der Images liegen jeweils im Image; Weitergabe/Änderungen nur im Rahmen der jeweiligen Lizenz.
- **Datenschutz:** Der Installer und der Stack senden keine Telemetrie, keine Analytics, keine externen Fonts/CDNs. SeaweedFS-Telemetrie ist abgeschaltet (`-telemetry=false`), Mailpit-Versionscheck aus. OpenPencil Cloud sendet nichts, solange `[error_tracking]` nicht konfiguriert ist (Template: nicht konfiguriert). Dokumente, Konten und Sitzungen bleiben im Container/Volume des Betreibers. Konten können in der Konsole/Account-Seite gelöscht werden; Backups enthalten personenbezogene Daten und sind entsprechend zu schützen.
- **Öffentlicher/gewerblicher Betrieb:** Impressum, Datenschutzerklärung, ggf. AVV und Löschkonzept sind Aufgabe des Betreibers (keine Rechtsberatung).
