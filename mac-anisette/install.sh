#!/bin/sh
# Installs the ipa-source mac-anisette server as a LaunchAgent of the current user.
#   sh install.sh 192.168.1.125        # IP of the Docker host that may use it
# Needs: Xcode Command Line Tools (xcode-select --install), automatic login of this user.
set -eu
ALLOW="${1:-}"
PORT="${ANISETTE_PORT:-6969}"
DIR="$HOME/Library/Application Support/ipa-source-anisette"
PLIST="$HOME/Library/LaunchAgents/de.ipa-source.anisette.plist"
HERE="$(cd "$(dirname "$0")" && pwd)"

[ "$(id -u)" = 0 ] && { echo "Bitte als normaler (automatisch angemeldeter) Benutzer ausführen, nicht als root."; exit 1; }
command -v swiftc >/dev/null || { echo "swiftc fehlt – erst: xcode-select --install"; exit 1; }
[ -n "$ALLOW" ] || echo "Hinweis: keine erlaubte IP angegeben – jeder im Netz kann den Server nutzen."

mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
echo "Baue anisette-server …"
swiftc -O "$HERE/anisette-server.swift" -o "$DIR/anisette-server"
"$DIR/anisette-server" --test

cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>de.ipa-source.anisette</string>
  <key>ProgramArguments</key><array><string>$DIR/anisette-server</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>ANISETTE_PORT</key><string>$PORT</string>
    <key>ANISETTE_ALLOW</key><string>$ALLOW</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$DIR/server.log</string>
  <key>StandardErrorPath</key><string>$DIR/server.log</string>
</dict></plist>
PL
launchctl bootout "gui/$(id -u)/de.ipa-source.anisette" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
sleep 2
curl -s "http://127.0.0.1:$PORT/v3/client_info" && echo
echo "Fertig. Log: $DIR/server.log"
echo "In ipa-source: ANISETTE_URL=http://<IP dieses Macs>:$PORT"
