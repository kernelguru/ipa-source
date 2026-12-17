# ipa-source für iOS

Native SwiftUI-App (ab iOS 17) als Fernbedienung für den ipa-source-Server.

- **Übersicht:** Serverstatus, Ablauf der Apple-ID-Apps, „Alle erneuern“
- **Bibliothek:** iOS- und tvOS-Apps, installieren per Apple-ID (WLAN, USB, Safari), mit eigenem Zertifikat (Safari) oder aufs Apple TV
- **Apple-ID:** SideStore / LiveContainer installieren, erneuern, Automatik an/aus, 2FA in der App
- **Geräte:** Pairing-Dateien mit UDID, „WLAN prüfen“, Datei teilen, Apple TV koppeln (PIN)
- **Mitteilungen:** lokale Erinnerung vor dem Ablauf (ohne Push-Server), Hintergrundabgleich, Meldung bei fehlgeschlagener Erneuerung
- **Teilen-Erweiterung:** IPA aus Dateien hochladen oder Link aus Safari an den Server geben; „Öffnen in ipa-source“ für .ipa
- **Kurzbefehle:** „Alle Apps erneuern“ (optional mit Warten), „Ablauf der Apps“, „IPA-Link senden“

## Bauen

GitHub Actions (`.github/workflows/ios-app.yml`) baut bei jeder Änderung unter `ios-app/` eine unsignierte IPA als Artefakt, ein Tag `ios-vX.Y.Z` erzeugt ein Release. Am einfachsten das Repo selbst als Quelle in ipa-source eintragen und die App von dort installieren.

Lokal: `brew install xcodegen && cd ios-app && xcodegen generate && open IPASource.xcodeproj`

## Anmeldung

Server-URL plus Benutzer und Passwort (die App legt ein eigenes API-Token an) oder direkt ein API-Token mit Scope `full`. Steht vor dem Server ein Login des Reverse-Proxys (z. B. Pangolin-SSO), muss `/api/` davon ausgenommen sein. Die Teilen-Erweiterung übernimmt die Anmeldung, wenn die Signatur eine gemeinsame Keychain-Gruppe erlaubt, sonst fragt sie einmal selbst nach Server und Token.
