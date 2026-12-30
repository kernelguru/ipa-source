# ipa-source

Selbst gehostete App-Source für **Feather, KravaSign, ESign, AltStore und SideStore**:
unsignierte IPAs aus GitHub-Releases, Actions-Artefakten, Web-Upload oder WebDAV,
verwaltet über ein Web-Admin mit REST-API.

- **Quellen überwachen:** eigene und fremde öffentliche Repos auf **GitHub, Codeberg, Gitea und Forgejo**.
  Neue Releases werden automatisch geladen. Die URL einfügen genügt, der Anbieter wird erkannt.
- **Link-Downloader** inkl. **iOS-Kurzbefehl**: Links aus Safari teilen, und der Server lädt die IPA.
- **GitHub-Quellen:** Releases und/oder Actions-Artefakte. Über einen Token oder GitHub-Login (Device Flow) verbunden,
  Repos werden aufgelistet und auf IPAs gescannt.
- **Upload** per Drag & Drop im Browser (in Teilen, fortsetzbar, auch für IPAs mit mehreren GB) oder per `curl` aus CI
- **WebDAV** unter `/dav/`: IPA hineinziehen → Import; jede App ist ein Ordner mit ihren Builds
- **Feeds**: `apps.json` (AltStore-Spezifikation 2.0) und `apps-legacy.json` (strenge Parser wie
  KravaSign/ESign). Optional privat über einen geheimen Schlüssel in der URL.
- **Automatik**: Bundle-ID, Version, Build, Mindest-iOS, Icon (inkl. Apple-CgBI-PNG-Fix),
  Privacy-Texte und Entitlements werden aus der IPA gelesen.
- **Aufbewahrung** pro Quelle (N Releases / M Artefakte), einzelne Builds fixierbar.
  Abgelaufene Artefakte bleiben lokal erhalten.
- **Icon-Designer**: Logo aus Datei, Zwischenablage oder Internet-URL, mit Hintergrund/Verlauf und Text/Emoji.
  Das Icon wird optional **direkt in die IPA eingebaut** (auch bei großen IPAs in Sekunden), automatisch auch in neue Builds.
  Leere oder fehlende Logos werden erkannt.
- **Signieren & Installieren auf dem Server**: zsign signiert IPAs mit deinem Zertifikat (.p12 + Profil). Installation
  direkt aus Safari per Link (OTA, `itms-services`) oder per USB an einem iPhone am Server (libimobiledevice). Damit
  fallen Signier-Apps auf dem iPhone weg, auch bei IPAs mit mehreren GB.
- **Webhook** für sofortigen Sync nach Release/Workflow-Run
- **API-first** (`/api/v1`, Bearer-Tokens mit Scopes), damit eine iOS-App später dieselbe API nutzen kann.
  Spezifikation: [`docs/openapi.yaml`](docs/openapi.yaml)

Nur Python-Standardbibliothek plus Starlette/Uvicorn, SQLite, kein Node-Build.

## Start

```bash
git clone https://github.com/kernelguru/ipa-source && cd ipa-source
cp .env.example .env        # BASE_URL anpassen
docker compose up -d --build
```

Dann `http://<host>:8080` öffnen und den Admin anlegen. Alternativ setzt du
`ADMIN_USER`/`ADMIN_PASSWORD` in der `.env`.

Hinter einem Reverse-Proxy mit HTTPS `COOKIE_SECURE=1` setzen. `BASE_URL` muss die Adresse
sein, unter der die iPhones den Server erreichen, denn alle Download-Links werden daraus gebaut.
`BASE_URL` lässt sich auch in den Einstellungen überschreiben.

### Fertiges Image

Der Workflow `.github/workflows/docker.yml` baut bei jedem Push nach `main`
`ghcr.io/kernelguru/ipa-source:latest` (amd64 + arm64). Weil das Repo privat ist, ist auch
das Image privat. Auf dem Host einmalig mit `docker login ghcr.io` anmelden (PAT mit
`read:packages`) und in der `docker-compose.yml` `image:` statt `build:` verwenden.

## GitHub verbinden

**Variante A – Token:** Unter *Einstellungen* einen Personal Access Token eintragen.
- fine-grained: Repository access auf die App-Repos, Permissions **Contents: Read-only** und **Actions: Read-only**
- classic: Scope `repo`

**Variante B – „Mit GitHub anmelden“ (Device Flow):** Einmalig unter
*GitHub → Settings → Developer settings → OAuth Apps* eine App anlegen (Homepage/Callback beliebig,
z. B. die BASE_URL) und **Enable Device Flow** anhaken. Die Client-ID in den Einstellungen eintragen,
auf „Mit GitHub anmelden“ klicken und den angezeigten Code auf github.com bestätigen.
Ein Callback auf den Server ist nicht nötig, das funktioniert also auch rein im LAN.

Danach unter *GitHub-Quellen → Aus meinen Repos wählen* die Repos scannen und hinzufügen.

## Fremde Quellen (GitHub, Codeberg, Gitea, Forgejo)

Unter **Quellen → Quelle hinzufügen** die Repo-URL einfügen, z. B. `https://github.com/claration/Feather` oder
`https://codeberg.org/owner/app`. GitHub oder Gitea/Forgejo wird automatisch erkannt. Für selbst gehostete
Gitea/Forgejo-Server zählt die Adresse aus der URL. Für private Gitea-Repos kann pro Quelle ein Token hinterlegt
werden (verschlüsselt gespeichert). Actions-Artefakte gibt es nur bei GitHub.

Abfragen an GitHub nutzen ETags. Unveränderte Antworten zählen dadurch nicht gegen das Limit. Ohne GitHub-Token
erlaubt GitHub trotzdem nur 60 Abfragen pro Stunde, bei vielen Quellen also einen Token hinterlegen (auch für fremde
öffentliche Repos genügt einer ohne besondere Rechte).

## Link-Downloader und iOS-Kurzbefehl

Unter **Downloads** eine URL eingeben, oder per API bzw. Kurzbefehl `POST /api/v1/downloads` mit `{"url": "…"}`. Erkannt werden:

- direkte `.ipa`-Links. Bricht die Verbindung ab, wird per HTTP-Range fortgesetzt.
- `itms-services://`-Installationslinks (die IPA wird aus dem Manifest geholt)
- Repo-, Release- und Tag-Seiten von GitHub, Codeberg, Gitea und Forgejo (neueste IPA, danach „Repo überwachen“ möglich)
- Dropbox-Freigabelinks
- beliebige Webseiten, die auf IPAs verlinken: Ein Link wird direkt geladen, bei mehreren fragt die Oberfläche nach.

**Kurzbefehl:** Die Anleitung steht in der Oberfläche unter *Downloads* (mit deiner Adresse und einem Button für ein
Token mit Scope `upload`). Apple lässt nur signierte Kurzbefehl-Dateien zu, deshalb baust du ihn einmal in der
Kurzbefehle-App (3 Aktionen) und kannst ihn danach per iCloud-Link teilen.
Hinter Pangolin den Pfad `/api/v1/downloads` freigeben, er ist durch das Token geschützt.

## Versionierung

Version und Build kommen immer aus der `Info.plist` der IPA (`CFBundleShortVersionString`,
`CFBundleVersion`). Gibt es gleiche Version + Build mehrfach, gilt die Priorität Release > Upload/WebDAV > Artefakt.
Für CI-Builds die Build-Nummer hochzählen, z. B.
`xcodebuild … CURRENT_PROJECT_VERSION=${{ github.run_number }}`.

## Große Dateien

Uploads über die Weboberfläche laufen in Teilen (Standard 32 MB, `UPLOAD_CHUNK_MB`). Dadurch
stören Body-Limits und Timeouts des Reverse-Proxys nicht, und ein abgebrochener Upload
lässt sich fortsetzen. Dafür einfach dieselbe Datei erneut wählen. Ein Größenlimit gibt es standardmäßig nicht
(`MAX_UPLOAD_MB=0`), geprüft wird nur der freie Speicherplatz.

Native Clients nutzen dieselbe API: `POST /api/v1/uploads/sessions` → `PUT …/{id}?offset=N` pro Teil
→ `POST …/{id}/complete` → `GET …/{id}` bis `status` `done` ist (siehe `docs/openapi.yaml`).

## Icons

Apps ohne Logo oder mit leerem Logo (einfarbig/transparent) sind in der App-Liste markiert.
Unter **Icon gestalten** baust du ein Icon und speicherst es:

- **nur Feed**: Das Icon erscheint in Feather/KravaSign/AltStore.
- **in Builds einbauen**: Die IPA bekommt `AppIcon60x60@2x/@3x.png` und die iPad-Größen, und in der `Info.plist`
  wird `CFBundleIconName` entfernt. Damit nutzt iOS die neuen Dateien statt des Icons aus der `Assets.car`,
  die selbst unverändert bleibt. Es werden nur die neuen Dateien plus das ZIP-Inhaltsverzeichnis
  angehängt. Das dauert unabhängig von der IPA-Größe Sekunden, danach wird die Prüfsumme neu berechnet.
- **künftige Builds automatisch**: Neue Releases, Artefakte und Uploads bekommen das Icon beim Import.

Hinweise: Alternative Icons der App bleiben unverändert. Bei einer bereits installierten App zeigt iOS das neue
Icon manchmal erst nach einer Neuinstallation. Während das Icon eingebaut wird, sollte der Build nicht gerade
heruntergeladen werden.

## Signieren & Installieren

Unter **Signieren & Installieren** ein Zertifikat hinterlegen: `.p12`, ihr Passwort und das passende
`.mobileprovision`. Der Server prüft das Passwort und ob Zertifikat und Profil zusammenpassen.
Das Passwort wird verschlüsselt in der Datenbank gespeichert, die Dateien liegen mit Rechten 600 unter
`/data/certs`. Wer Zugriff auf das komplette Volume hat (inkl. `secret.key`), kann es entschlüsseln.

Auf der App-Seite bei einem Build auf **Installieren** tippen. Der Server signiert mit zsign (1,5 GB in etwa 10 s,
Stufe `SIGN_ZIP_LEVEL=0`).

**Bundle-ID:** Wie bei Feather/KravaSign behält die App ihre Bundle-ID, auch wenn das Profil eine explizite App-ID hat.
Die Entitlements kommen aus dem Profil. So lassen sich mit einem Zertifikat mehrere Apps nebeneinander installieren.
Unter *Erweitert* im Signier-Dialog kann eine eigene Bundle-ID gesetzt werden (installiert die App ein zweites Mal).
Pro Zertifikat gibt es den Schalter „Bundle-ID an Profil anpassen“, nur für Profile, die das wirklich verlangen.
Dann ersetzen sich aber alle Apps dieses Profils gegenseitig.
Danach gibt es zwei Wege:

**1. Per Link (OTA):** Auf dem iPhone in Safari „Auf diesem Gerät installieren“ antippen, oder vom Rechner den Link
`https://<host>/install/<token>` aufs iPhone schicken. iOS lädt die App selbst vom Server, ganz ohne Signier-App.
Voraussetzungen:
- `BASE_URL` mit `https://` und gültigem Zertifikat (Let's Encrypt reicht)
- das iPhone muss im Provisioning-Profil stehen (Development/Ad Hoc), bei Enterprise-Profilen jedes Gerät
- hinter Pangolin/Authelia o. ä. den Pfad **`/install/*`** ohne Login freigeben (Bypass-Regel). Die Links enthalten
  einen geheimen Token.

**2. Per USB:** iPhone an den Docker-Host anschließen.
```bash
apt install usbmuxd          # auf dem Host
```
In der `docker-compose.yml` `- /var/run/usbmuxd:/var/run/usbmuxd` aktivieren, Container neu starten.
Unter *Signieren & Installieren → Geräte* erscheint das iPhone; einmal **Koppeln** und auf dem iPhone „Vertrauen“
bestätigen. Danach bei einer signierten IPA „Per USB installieren“ wählen. Läuft Docker in einer VM oder einem LXC,
muss das USB-Gerät dorthin durchgereicht werden. Alternativ `USBMUXD_EMBEDDED=1` mit
`devices: ["/dev/bus/usb:/dev/bus/usb"]` und `privileged: true`. Dann läuft usbmuxd im Container, und die Kopplung
liegt in `/data/lockdown`.

**usbmuxd hängt?** Dann lädt die Geräteliste nicht, und die Weboberfläche meldet „usbmuxd antwortet nicht“.
Abhilfe auf dem Host: hängenden Prozess beenden (`kill -9 $(pidof usbmuxd)`), `rc-service usbmuxd restart`
(bzw. `systemctl restart usbmuxd`) und danach den Container neu starten, weil der eingebundene Socket sonst
noch auf den alten zeigt. Automatisch erledigt das `scripts/usbmuxd-watchdog.sh` (jede Minute per cron):
```sh
cp scripts/usbmuxd-watchdog.sh /usr/local/sbin/usbmuxd-watchdog && chmod 755 /usr/local/sbin/usbmuxd-watchdog
echo '* * * * * /usr/local/sbin/usbmuxd-watchdog' >> /etc/crontabs/root   # Alpine; sonst crontab -e
rc-update add crond default && rc-service crond start
usbmuxd-watchdog -v                                                     # einmal testen
```
Es erkennt einen abgestürzten **und** einen hängenden usbmuxd (Prozess da, aber keine Antwort innerhalb von
8 s, zweimal geprüft), beendet ihn notfalls mit `kill -9`, startet ihn neu und startet den Container
`ipa-source` neu. Name und Wartezeit über `CONTAINER=…` / `PROBE_TIMEOUT=…` in
`/etc/default/usbmuxd-watchdog`. Meldungen landen im Syslog (`grep usbmuxd-watchdog /var/log/messages`).

**Docker in einer Hyper-V-VM (Windows-Host):** Hyper-V reicht USB nicht durch. Zwei Wege:
- *usbipd-win*: Auf Windows `usbipd bind --busid <ID>`, in der VM `usbip attach -r <Windows-IP> -b <ID>`
  (Paket `usbip`/`linux-tools`, Modul `vhci-hcd`). Danach usbmuxd in der VM wie oben.
- *Apple Mobile Device Service* (kommt mit iTunes oder der App „Apple Geräte“): Er lauscht auf `127.0.0.1:27015`.
  Auf Windows nur für die VM weiterleiten, z. B.
  `netsh interface portproxy add v4tov4 listenaddress=<Windows-IP Richtung VM> listenport=27015 connectaddress=127.0.0.1 connectport=27015`,
  dazu eine Firewall-Regel nur für die VM-IP. Im Container dann `USBMUXD_SOCKET_ADDRESS=<Windows-IP>:27015` setzen.
  **Den Port nie im ganzen LAN öffnen**, sonst kann jeder im Netz auf das angeschlossene iPhone zugreifen.

Ohne USB funktioniert immer die Installation per Link (OTA).

**Optionen und Tweaks:** Im Signier-Dialog (und in der iOS-App) wählbar, pro App gemerkt, Standardwerte unter
„Signieren“. Schalter: File Picker Fix, Game Mode, ProMotion, Dateifreigabe, Dokumente-Browser, iPad-Vollbild,
Hell/Dunkel, Liquid Glass an/aus, Mindest-iOS, Zusatz an der Bundle-ID, URL-Schemes oder Watch-App entfernen,
Name und Version. Eigene **Tweaks** (`.dylib`, `.deb`) lädst du einmal hoch und hakst sie pro App an. Braucht ein Tweak
Substrate, kommt automatisch [ElleKit](https://github.com/tealbathingsuit/ellekit) mit (BSD-Lizenz, `fixes/bin/`).
Die Arbeit macht `helpers/ipas-tweak` (Rust), derselbe Code steckt in der iOS-App. Bei Apple-ID-Installationen
gelten nur die einfachen Schalter.

Der *File Picker Fix* stellt den Datei-Dialog auf „Kopie importieren“ um, damit verschwinden
„keine Berechtigung“-Fehler beim Import. Ordner-Auswahl bleibt unverändert, Dateien liegen kurzzeitig doppelt.
Quelle: `fixes/filepicker/FilePickerFix.m`, gebaut vom Workflow `fixes.yml`.

Pro App und Zertifikat wird nur die neueste signierte Kopie aufbewahrt (`/data/signed`).

**Speicherbedarf beim Signieren:** Der Server entpackt die IPA selbst, zsign signiert den Ordner, danach wird
neu gepackt. Jede Datei wird gelöscht, sobald sie in der neuen IPA steckt. Nötig ist etwa *entpackte Größe +
größte Einzeldatei* an freiem Platz in `/data`. Die entpackte Größe kann deutlich über der IPA-Größe liegen.
Vor dem Start wird das geprüft und mit konkreten Zahlen gemeldet. ZIP64 (Dateien und IPAs über 4 GB) wird
unterstützt, Programme und Frameworks behalten bzw. bekommen das Ausführrecht.

## Pairing-Dateien (StikDebug, SideStore, Feather …)

Seite **Pairing-Dateien**: iPhone per USB an den Server (wie bei der USB-Installation, usbmuxd muss
eingebunden sein), einmal koppeln, dann:

- **Pairing-Datei** (klassisch, `UDID.plist`): Pair-Record des Servers plus UDID. Optional wird dabei
  *WLAN-Debugging* eingeschaltet, damit StikDebug & Co. danach ohne Kabel arbeiten.
- **RPPairing** (iOS 17.4+): das neue Format, wird über USB ohne weitere Abfrage erzeugt.
- **In App schreiben**: listet die installierten Apps und schreibt die Datei direkt in deren Dokumente
  (StikDebug, StikStore, Feather, Ksign, SideStore, LiveContainer, Antrag, Protokolle, SparseBox, EnsWilde,
  Reynard, StosDebug …). Mit „alle Apps zeigen“ auch beliebige Ziele.
- **WLAN prüfen / WLAN erneuern**: sucht das iPhone im WLAN, prüft, ob es die Kopplung noch akzeptiert, und
  schreibt die Datei erneut in alle Apps, in die sie schon einmal ging (z. B. nach einer Neuinstallation von StikDebug).
- **Apple Watch:** *WLAN prüfen* (und das Koppeln per USB) liest auch die mit dem iPhone gekoppelten Uhren und zeigt
  deren UDID. Name, Modell und watchOS-Version erscheinen nur, wenn das iPhone sie herausgibt.
- **Nur RPPairing reicht:** Prüfen, „In App schreiben“ und die Apple-ID-Installation funktionieren per WLAN
  auch nur mit einer RPPairing-Datei – der Server baut dann wie Xcode einen verschlüsselten Tunnel zum iPhone
  auf (iOS 17.4+). Ist zusätzlich eine klassische Pairing-Datei vorhanden, nimmt er diese.
- **Koppeln über WLAN** ohne Kabel geht nur mit RPPairing ab **iOS 27**. Dabei meldet sich der Server im
  WLAN als koppelbarer Computer (`_remotepairing-pairable-host._tcp`, Name = `PAIRING_HOST_NAME`, Standard
  „ipa-source“). Am iPhone diesen Computer zum Koppeln wählen und die PIN eingeben, die die Weboberfläche
  anzeigt. Die klassische Kopplung braucht beim ersten Mal immer USB.

Das iPhone wird im WLAN per mDNS gefunden. Dafür muss der Container im Host-Netz laufen
(`network_mode: host`, dann entfällt `ports:`; ist Port 8080 auf dem Host belegt, `LISTEN_PORT` setzen
und im Reverse-Proxy das Ziel anpassen), sonst die IP von Hand eintragen. Der Server merkt sich die
zuletzt gefundene IP.

Die Dateien liegen verschlüsselt in der Datenbank (Schlüssel `/data/secret.key`) und lassen sich jederzeit
löschen. **Wer eine Pairing-Datei hat, kann das iPhone im Netz steuern** – nicht weitergeben und
`/api/v1/pairing` im Reverse-Proxy nicht freigeben.

Werkzeug: `helpers/ipas-pair` (Rust, auf Basis der MIT-lizenzierten Bibliothek
[idevice](https://github.com/jkcoxson/idevice)), wird beim Docker-Build mitgebaut.

## Apple-ID-Installation (LiveContainer + SideStore, kostenloses Konto)

Seite **Apple-ID-Installation**: Mit einer (Zweit-)Apple-ID signiert der Server Apps über das kostenlose
Entwicklerkonto und installiert sie per WLAN oder USB – wie iloader, nur vom Server aus.

1. **Anisette-Server auf macOS-Basis.** Apple akzeptiert seit Oktober 2026 keine Anisette-Daten mehr, die
   mit Android-Bibliotheken erzeugt werden (z. B. `dadoum/anisette-v3-server`, Fehler 401/-80045).
   - **Eigener Mac oder macOS-VM:** `mac-anisette/` auf den Mac kopieren, einen Benutzer mit automatischer
     Anmeldung einrichten, `xcode-select --install`, dann `sh mac-anisette/install.sh <IP des Docker-Hosts>`.
     Das installiert einen kleinen Dienst (Port 6969), der die Daten direkt von macOS holt. In ipa-source
     `ANISETTE_URL=http://<IP des Macs>:6969` setzen – ipa-source erkennt den Mac und übernimmt dessen Geräte-ID.
   - **Ohne Mac:** einen öffentlichen Mac-Server nutzen, z. B. `ANISETTE_URL=https://mac-ani.jkcoxson.com`
     (bekommt weder Passwort noch 2FA-Code, nur die Kennung des virtuellen Macs).
2. Apple-ID und Passwort eintragen, den Zwei-Faktor-Code eingeben. Das Passwort wird verschlüsselt gespeichert,
   damit die Erneuerung ohne dich läuft.
3. Für das iPhone muss eine Pairing-Datei existieren (Seite **Pairing-Dateien**, einmal per USB).
4. „LiveContainer + SideStore“ (Stable/Nightly), „SideStore“ oder eine IPA per Link wählen und installieren:
   **per WLAN** (klassische Pairing-Datei oder RPPairing-Tunnel), **per USB** oder **per Safari** – dann signiert
   der Server nur und zeigt einen Installationslink (`/install/sl-…`, braucht HTTPS; ob iOS Apps vom kostenlosen
   Konto so annimmt, ist nicht garantiert). Für Safari genügt die UDID, eine Pairing-Datei ist nicht nötig.
   Eigene Apps aus der Bibliothek: auf der App-Seite beim Build **Apple-ID**.
   Bei SideStore schreibt der Server die Pairing-Datei gleich mit hinein – immer nur eine: RPPairing, wenn
   vorhanden (iOS 17.4+), sonst die klassische (eine zusammengeführte Datei lehnt neueres SideStore ab).
   Mit RPPairing **SideStore Nightly (0.7)** nehmen; Stable 0.6.x kann es nicht und meldet beim Aktualisieren
   „nicht mit WLAN/VPN verbunden“.

Kostenloses Konto: Apps laufen **7 Tage**, höchstens **3 Apps** gleichzeitig, wenige neue App-IDs pro Woche
(Unter-Bundles teilen sich deshalb die App-ID der Haupt-App). Der Server erneuert installierte Apps automatisch
etwa 1,5 Tage vor Ablauf per WLAN (abschaltbar pro App). Sind alle Zertifikatsplätze belegt, widerruft er nur
Zertifikate, die er selbst angelegt hat (Name „ipa-source“), nie das von SideStore oder einem anderen Computer.

Werkzeug: `helpers/ipas-sideload` (Rust, auf Basis der MIT-lizenzierten Bibliothek
[isideload](https://github.com/nab138/isideload), die auch iloader verwendet).

## Apple TV (tvOS)

- **Bibliothek:** Beim Import erkennt ipa-source die Plattform (iPhone/iPad oder Apple TV). Apple-TV-Apps
  bekommen ein eigenes Abzeichen und einen Filter auf der Apps-Seite; dieselbe Bundle-ID darf es je Plattform
  einmal geben (z. B. Netzvogel und Netzvogel-tvOS).
- **Feeds:** `apps.json` und `apps-legacy.json` enthalten nur noch iPhone/iPad-Apps (Feather, KravaSign …),
  Apple-TV-Apps stehen im eigenen Feed `apps-tvos.json` (im Reverse-Proxy ggf. wie `apps.json` freigeben).
- **Koppeln:** Am Apple TV Einstellungen → Fernbedienungen und Geräte → Fernbedienungs-App und Geräte öffnen,
  dann auf **Pairing-Dateien → Apple TV koppeln** suchen, wählen und die PIN vom Fernseher eingeben
  (RPPairing, per WLAN, braucht `network_mode: host`). Nach tvOS-Updates meist neu koppeln.
- **Installieren:** Auf der App-Seite beim Build **Auf Apple TV**:
  - *mit Apple-ID* (kostenloses Konto, 7 Tage, automatische Erneuerung; die 3-App-Grenze teilt sich das
    Apple TV mit dem iPhone) – signiert für tvOS über eine leicht angepasste isideload-Kopie
    (`helpers/vendor/`), installiert über den WLAN-Tunnel;
  - *mit eigenem Zertifikat* – braucht ein **tvOS-Provisioning-Profil** (bei den Zertifikaten als „tvOS“
    markiert), signiert mit zsign, installiert über den WLAN-Tunnel.
- **Installierte Apps:** **Pairing-Dateien → Installierte Apps** beim Apple TV (oder Tab *Installiert* in der
  iPhone-App) liest die selbst installierten Apps über den WLAN-Tunnel und vergleicht sie mit der Bibliothek.
  Die letzte Liste bleibt gespeichert, Updates werden also auch bei ausgeschaltetem Apple TV angezeigt.
  *Aktualisieren* nimmt dasselbe Konto bzw. Zertifikat wie beim letzten Mal (nur bei Apps, die ipa-source installiert
  hat, sonst einmal auswählen). *Deinstallieren* löscht auch die Daten der App und beendet die automatische Erneuerung.

## Upload aus CI

Token mit Scope `upload` erstellen (*Feed & Zugänge*), dann:

```bash
curl -fsS -X PUT -H "Authorization: Bearer $IPA_SOURCE_TOKEN" \
  --data-binary @MyApp.ipa \
  "$IPA_SOURCE_URL/api/v1/uploads?filename=MyApp.ipa&notes=Build%20123"
```

## WebDAV

`https://<host>/dav/`. Anmeldung mit Benutzer + Passwort oder Benutzer + API-Token
(Scope `full` oder `upload`). IPAs in den **Hauptordner** legen. Sie werden innerhalb weniger Sekunden
importiert und erscheinen dann im Ordner der App. Builds lassen sich dort auch löschen.
Getestet mit curl; Finder, Windows-Explorer, Cyberduck und rclone nutzen dieselben Methoden.

## Daten

Alles liegt im Volume `/data`: `ipa-source.db` (SQLite), `storage/` (IPAs + Icons),
`inbox/` (WebDAV-Eingang), `secret.key` (Cookie-Signatur).
Backup = Ordner kopieren.

## Entwicklung

```bash
pip install -r requirements.txt
DATA_DIR=./data BASE_URL=http://127.0.0.1:8080 uvicorn app.main:app --reload --port 8080
python tests/test_api.py      # End-to-End-Test gegen einen frischen Server
```
