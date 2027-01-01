# ipa-source für iOS

Native SwiftUI-App im Liquid-Glass-Design (ab iOS 26) als Fernbedienung für den ipa-source-Server.

- **Übersicht:** Serverstatus, Ablauf der Apple-ID-Apps, „Alle erneuern“
- **Bibliothek:** iOS- und tvOS-Apps, installieren per Apple-ID (WLAN, USB, Safari), mit eigenem Zertifikat (Safari) oder aufs Apple TV
- **Installiert:** Apps auf diesem iPhone mit Version, verfügbare Updates einzeln oder alle auf einmal; ebenso die Apps auf dem Apple TV (über den Server), dort auch deinstallieren
- **Optionen und Tweaks:** Signier-Schalter wie bei Feather, eigene .dylib/.deb, Name, Icon, Bundle-ID; pro App oder als Standard
- **Apple-ID:** SideStore / LiveContainer installieren, erneuern, Automatik an/aus, 2FA in der App
- **Geräte:** Pairing-Dateien mit UDID (auch der gekoppelten Apple Watch), „WLAN prüfen“, Datei teilen, Apple TV koppeln (PIN)
- **Mitteilungen:** lokale Erinnerung vor dem Ablauf (ohne Push-Server), Hintergrundabgleich, Meldung bei fehlgeschlagener Erneuerung
- **Teilen-Erweiterung:** IPA aus Dateien hochladen oder Link aus Safari an den Server geben; „Öffnen in ipa-source“ für .ipa
- **Kurzbefehle:** „Alle Apps erneuern“ (optional mit Warten), „Ablauf der Apps“, „IPA-Link senden“

## Dieses iPhone (ohne Server-Umweg)

Unter „Geräte“ › „Dieses iPhone“:

- **Eingebautes VPN** (Network Extension, wie LocalDevVPN): Verbindungen an 10.7.0.1 gehen zurück aufs iPhone. Braucht ein Zertifikat mit Network-Extension-Recht.
- **Pairing auf dem Gerät:** „Als Computer koppeln (iOS 27)“ – ipa-source erscheint am iPhone als Computer, PIN kommt in der App und als Mitteilung. Alternativ „Mit Code vom Gerät koppeln“.
- Pairing-Datei **in StikDebug, SideStore, LiveContainer, Feather …** kopieren (house_arrest über das VPN), **auf den Server laden** oder teilen.
- **Signieren** mit eigenem Zertifikat (.p12 + .mobileprovision) auf dem iPhone oder mit einem Zertifikat des Servers.
- **Ohne Umweg:** Mit Server-Zertifikat (oder unverändert) schreibt die App die IPA schon beim Laden in den Installationsordner von iOS, in Stücken von 16 MB mit Wiederholung bei Aussetzern. Liefert ein Proxy keine Teilstücke (HTTP Range), lädt sie die IPA wie früher erst ganz. Mit Zertifikat auf dem iPhone bleibt es bei Laden, Signieren, Übertragen.
- **Installieren** direkt über das VPN oder per Safari: lokaler Server auf 127.0.0.1 liefert die IPA, das Manifest kommt per HTTPS vom ipa-source-Server.

Technik: Rust-Kern `helpers/ipas-core` (idevice, apple-codesign-quick) als statische Bibliothek, gebaut im iOS-Workflow.

## Bauen

GitHub Actions (`.github/workflows/ios-app.yml`) baut bei jeder Änderung unter `ios-app/` eine unsignierte IPA als Artefakt, ein Tag `ios-vX.Y.Z` erzeugt ein Release. Am einfachsten das Repo selbst als Quelle in ipa-source eintragen und die App von dort installieren.

Lokal: `brew install xcodegen && cd ios-app && xcodegen generate && open IPASource.xcodeproj`

## Anmeldung

Server-URL plus Benutzer und Passwort (die App legt ein eigenes API-Token an) oder direkt ein API-Token mit Scope `full`. Steht vor dem Server ein Login des Reverse-Proxys (z. B. Pangolin-SSO), muss `/api/` davon ausgenommen sein. Die Teilen-Erweiterung übernimmt die Anmeldung, wenn die Signatur eine gemeinsame Keychain-Gruppe erlaubt, sonst fragt sie einmal selbst nach Server und Token.

## Bildschirmfotos

`.github/workflows/ios-preview.yml` startet die App bei einem Push auf `preview/**` im Simulator gegen einen Server mit Beispieldaten und legt Bilder aller Bildschirme als Artefakt ab.
