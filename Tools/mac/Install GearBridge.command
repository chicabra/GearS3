#!/bin/bash
# Installs (or updates) Gear Bridge on the iPhone plugged into this Mac, using Apple's own Xcode tools.
# It downloads the latest project from github.com/chicabra/GearS3, signs it with the Apple ID already
# signed in to Xcode, and installs it. It never asks for or sees your Apple ID password.
REPO="chicabra/GearS3"
HOME_DIR="$HOME/Library/Application Support/GearBridge"
AGENT="$HOME/Library/LaunchAgents/fr.chicabra.gearbridge.update.plist"
AUTO=0; [ "$1" = "--auto" ] && AUTO=1      # run by macOS in the background: never waits for a key
if [ $AUTO = 1 ]; then WORK="$HOME_DIR/work"; else WORK="$HOME/Downloads/GearBridge-install"; fi
LOG="$WORK/log.txt"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p "$WORK" "$HOME_DIR"; : > "$LOG"
say(){ echo; echo "$*" | tee -a "$LOG"; }
stop(){ say "STOP: $*"; [ $AUTO = 1 ] && exit 1; echo; read -r -p "Appuie sur Entrée pour fermer / Press Enter to close"; exit 1; }
pause(){ [ $AUTO = 1 ] && { echo "needs you: $1" >> "$LOG"; exit 0; }; echo; read -r -p "$1"; }

say "=== Gear Bridge, $(date) === macOS $(sw_vers -productVersion)"

# Which version is the newest, and is there anything to do?
LATEST=$(curl -fsSI "https://github.com/$REPO/releases/latest" 2>>"$LOG" | tr -d '\r' | sed -nE 's#^[Ll]ocation:.*/tag/(build-[0-9]+)$#\1#p')
[ -n "$LATEST" ] || stop "GitHub ne répond pas."
if [ $AUTO = 1 ]; then
  read -r HAVE WHEN < "$HOME_DIR/installed" 2>/dev/null
  AGE=$(( ($(date +%s) - ${WHEN:-0}) / 86400 ))
  # Same version and signature younger than 5 days (Apple's free signature lasts 7): nothing to do.
  [ "$HAVE" = "$LATEST" ] && [ $AGE -lt 5 ] && { say "à jour : $LATEST"; exit 0; }
fi
opened(){ [ $AUTO = 1 ] || open -a Xcode; }

# 1. Xcode ready?
[ -d "$DEVELOPER_DIR" ] || stop "Xcode est introuvable dans Applications."
until xcodebuild -checkFirstLaunchStatus >>"$LOG" 2>&1 && xcodebuild -version >>"$LOG" 2>&1; do
  say "Xcode n'est pas encore initialisé. Je l'ouvre : accepte la licence et laisse-le finir d'installer ses composants."
  opened; pause "Quand Xcode est prêt, appuie sur Entrée"
done
say "$(xcodebuild -version | tr '\n' ' ')"

# 2. Which Apple team signs?
team(){
  T=$(defaults read com.apple.dt.Xcode 2>/dev/null | grep -oE 'teamID = "?[A-Z0-9]{10}' | grep -oE '[A-Z0-9]{10}$' | sort -u | head -1)
  [ -z "$T" ] && T=$(security find-certificate -c "Apple Development" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | grep -oE 'OU ?= ?[A-Z0-9]{10}' | grep -oE '[A-Z0-9]{10}$')
  echo "$T"; }
TEAM=$(team)
while [ -z "$TEAM" ]; do
  say "Aucun Apple ID dans Xcode. Je l'ouvre : menu Xcode > Settings (Réglages) > Apple Accounts > + , et connecte-toi."
  opened; pause "Quand ton compte apparaît avec une équipe (Personal Team), appuie sur Entrée"
  TEAM=$(team)
done
say "Equipe de signature : $TEAM"

# 3. The iPhone
find_phone(){
  xcrun devicectl list devices --json-output "$WORK/devices.json" >>"$LOG" 2>&1
  xcrun python3 - "$WORK/devices.json" <<'PY' 2>>"$LOG"
import json, sys
try: devices = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception: devices = []
best = None
for d in devices:
    h, c, p = d.get("hardwareProperties", {}), d.get("connectionProperties", {}), d.get("deviceProperties", {})
    if h.get("deviceType") != "iPhone": continue
    score = (c.get("transportType") == "wired") * 4 + (c.get("tunnelState") == "connected") * 2 + (c.get("pairingState") == "paired")
    if best is None or score > best[0]:
        best = (score, d.get("identifier", "-"), h.get("udid", "-"), c.get("pairingState", "-"), p.get("developerModeStatus", "-"), p.get("osVersionNumber", "-"), c.get("transportType", "-"))
if best: print(*best[1:])
PY
}
while :; do
  read -r DEV UDID PAIR DEVMODE IOS WIRE <<< "$(find_phone)"
  if [ -z "$DEV" ]; then say "Je ne vois pas l'iPhone. Branche-le, déverrouille-le et touche « Se fier » s'il le demande."; pause "Puis appuie sur Entrée"; continue; fi
  if [ "$PAIR" != "paired" ]; then
    say "iPhone trouvé, pas encore associé ($PAIR). Regarde l'iPhone et accepte la demande."
    xcrun devicectl manage pair --device "$DEV" >>"$LOG" 2>&1; pause "Puis appuie sur Entrée"; continue; fi
  if [ "$DEVMODE" = "disabled" ]; then
    say "Active le mode développeur sur l'iPhone : Réglages > Confidentialité et sécurité > Mode développeur. L'iPhone redémarre."
    pause "Une fois redémarré et déverrouillé, appuie sur Entrée"; continue; fi
  break
done
say "iPhone : iOS $IOS, $WIRE, mode développeur $DEVMODE"

# 4. Latest project
say "Téléchargement de la dernière version..."
curl -fsSL -o "$WORK/project.zip" "https://github.com/$REPO/releases/download/$LATEST/GearBridge-project.zip" 2>>"$LOG" || stop "Téléchargement impossible."
SRC=$(mktemp -d "${TMPDIR:-/tmp}/gearbridge.XXXXXX")
unzip -qo "$WORK/project.zip" -d "$SRC" || stop "Archive illisible."
cat "$SRC/VERSION" 2>/dev/null | tee -a "$LOG"

# 5. Build and sign. A free account needs an identifier nobody else uses, so the team is part of it.
BUNDLE="fr.chicabra.gearbridge.$(echo "$TEAM" | tr 'A-Z' 'a-z')"
build(){
  (cd "$SRC" && xcodebuild -project GearBridge.xcodeproj -scheme GearBridge -configuration Release \
    -destination "$1" -derivedDataPath "$SRC/build" -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
    CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$TEAM" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE" build) > "$WORK/build.log" 2>&1; }
say "Compilation et signature, quelques minutes. Si macOS demande l'accès au trousseau : mot de passe du Mac, puis « Toujours autoriser »."
OK=0; build "platform=iOS,id=$UDID" && OK=1
if [ $OK = 0 ] && grep -qiE "is not installed|download.*platform" "$WORK/build.log"; then
  say "Il manque à Xcode le composant iOS (plusieurs Go)."
  pause "Entrée pour le télécharger, Ctrl+C pour arrêter"
  xcodebuild -downloadPlatform iOS 2>&1 | tee -a "$LOG"
  build "platform=iOS,id=$UDID" && OK=1
fi
[ $OK = 0 ] && grep -qi "Unable to find a d" "$WORK/build.log" && build "generic/platform=iOS" && OK=1
if [ $OK = 0 ]; then grep -E "error:" "$WORK/build.log" | sort -u | head -12 | tee -a "$LOG"; stop "La compilation a échoué. Claude peut lire le journal, dis-lui simplement « ça a échoué »."; fi

# 6. Install and open
say "Installation sur l'iPhone..."
APP="$SRC/build/Build/Products/Release-iphoneos/GearBridge.app"
xcrun devicectl device install app --device "$DEV" "$APP" 2>&1 | tee -a "$LOG"
[ "${PIPESTATUS[0]}" = 0 ] || stop "L'installation a échoué. Dis-le à Claude, il peut lire le journal."
say "INSTALLED $BUNDLE $LATEST"
echo "$LATEST $(date +%s)" > "$HOME_DIR/installed"
[ $AUTO = 1 ] && { rm -rf "$SRC"; osascript -e "display notification \"$LATEST\" with title \"Gear Bridge mis à jour\"" >/dev/null 2>&1; exit 0; }
if ! xcrun devicectl device process launch --terminate-existing --device "$DEV" "$BUNDLE" >>"$LOG" 2>&1; then
  say "Dernière étape sur l'iPhone : Réglages > Général > VPN et gestion de l'appareil > ton Apple ID > Faire confiance. Puis ouvre Gear Bridge."
fi
rm -rf "$SRC"
say "Terminé."

# 7. Automatic updates: a small macOS background task, only if you say yes.
if [ -f "$AGENT" ]; then
  read -r -p "Mises à jour automatiques actives. Les arrêter ? [o/N] " A
  case "$A" in [oOyY]*) launchctl bootout "gui/$(id -u)" "$AGENT" 2>/dev/null; rm -f "$AGENT"; say "Arrêtées.";; *) cp "$0" "$HOME_DIR/update.command";; esac
else
  echo "Ce Mac peut installer seul chaque nouvelle version par Wi-Fi et renouveler la signature Apple (7 jours)."
  echo "Tout ce qui est publié sur github.com/$REPO sera alors installé sans te demander."
  read -r -p "Activer les mises à jour automatiques ? [o/N] " A
  case "$A" in [oOyY]*)
    cp "$0" "$HOME_DIR/update.command"; mkdir -p "$HOME/Library/LaunchAgents"
    cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>fr.chicabra.gearbridge.update</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$HOME_DIR/update.command</string><string>--auto</string></array>
  <key>StartInterval</key><integer>1800</integer>
</dict></plist>
PLIST
    launchctl bootout "gui/$(id -u)" "$AGENT" 2>/dev/null
    launchctl bootstrap "gui/$(id -u)" "$AGENT" 2>>"$LOG" && say "Activées : vérification toutes les 30 minutes quand le Mac est allumé." || say "Activation impossible.";;
  esac
fi
pause "Appuie sur Entrée pour fermer"
