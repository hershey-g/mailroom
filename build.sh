#!/bin/bash
# Builds Mailroom.app (mail + calendar) with Dayroom.app (calendar on its own) tucked inside it.
#
#   ./build.sh                 build into build/public
#   ./build.sh --install       ...and install to ~/Applications
#   ./build.sh --run           ...install and (re)launch
#   ./build.sh --personal ...  same, as Hershey's own copies (own app IDs and settings, never auto-updated)
#   ./build.sh --release       universal, Developer ID signed, installer pkg in dist/, notarized
#                              (notarizing needs: xcrun notarytool store-credentials notary ...)
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(tr -d '[:space:]' < VERSION)
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
FLAVOR=public; INSTALL=0; RUN=0; RELEASE=0
for a in "$@"; do
  case $a in
    --personal) FLAVOR=personal ;;
    --install) INSTALL=1 ;;
    --run) INSTALL=1; RUN=1 ;;
    --release) RELEASE=1 ;;
    *) echo "unknown option $a"; exit 1 ;;
  esac
done
[ $RELEASE = 1 ] && FLAVOR=public

#       name                   exec (max 15 chars) bundle id                 url scheme  icon
if [ $FLAVOR = public ]; then
  SUITE=com.hersheyg.mailroom.shared; UPDATES=true; SEPARATE=false
  MAIL=("Mailroom"             Mailroom           com.hersheyg.mailroom      mailroom    mailroom)
  CAL=("Dayroom"               Dayroom            com.hersheyg.dayroom       dayroom     dayroom)
else
  SUITE=com.hersheyg.personalapps; UPDATES=false   # personal copies never pull the public installer
  SEPARATE=true                                     # personal: mail and calendar are separate apps
  # Named like the public apps, but the app IDs stay the old ones so sign-ins, settings and
  # notification permissions carry over from when these were "Gmail" and "Google Calendar".
  MAIL=("Mailroom"             Mailroom           com.hersheyg.gmail         hgmail      mailroom)
  CAL=("Dayroom"               Dayroom            com.hersheyg.calendar      hgcalendar  dayroom)
fi

OUT="build/$FLAVOR"
rm -rf build && mkdir -p "$OUT" build/icons build/obj
SDK="$(xcrun --show-sdk-path --sdk macosx)"

compile() {
  swiftc -O -swift-version 5 -target "$1-apple-macos14.0" -sdk "$SDK" Sources/*.swift -o "build/obj/app-$1"
}
compile arm64
if [ $RELEASE = 1 ]; then
  compile x86_64
  lipo -create build/obj/app-arm64 build/obj/app-x86_64 -output build/obj/app
else
  cp build/obj/app-arm64 build/obj/app
fi

swiftc -O -swift-version 5 -sdk "$SDK" Tools/mkicon/main.swift Sources/IconArt.swift -o build/obj/mkicon
make_icns() {  # $1 = mail|calendar|mailroom|dayroom
  [ -f "build/icons/$1.icns" ] && return
  local set="build/icons/$1.iconset"; mkdir -p "$set"
  build/obj/mkicon "$1" "build/icons/$1-1024.png"
  for s in 16 32 128 256 512; do
    sips -z $s $s "build/icons/$1-1024.png" --out "$set/icon_${s}x${s}.png" >/dev/null
    d=$((s*2)); sips -z $d $d "build/icons/$1-1024.png" --out "$set/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$set" -o "build/icons/$1.icns"
}

# Dock tile plug-in: keeps the calendar app's Dock icon on today's date (and its badge) while it's closed.
dock_tile() {  # $1 app path, $2 bundle id, $3 icon style
  local plug="$1/Contents/PlugIns/DateTile.docktileplugin"
  mkdir -p "$plug/Contents/MacOS" "$plug/Contents/Resources"
  local archs="-arch arm64"; [ $RELEASE = 1 ] && archs="-arch arm64 -arch x86_64"
  clang -bundle -fobjc-arc -O2 -mmacosx-version-min=14.0 $archs -isysroot "$SDK" -framework Cocoa \
    Tools/DateTile/DateTile.m -o "$plug/Contents/MacOS/DateTile"
  sed -e "s/__ID__/$2/g" -e "s/__VERSION__/$VERSION/g" -e "s/__BUILD__/$BUILD/g" -e "s/__SUITE__/$SUITE/g" \
    -e "s/__ICON__/$3/g" Tools/DateTile/Info.plist > "$plug/Contents/Info.plist"
  build/obj/mkicon "$3-blank" "$plug/Contents/Resources/blank.png"
  sips -z 512 512 "$plug/Contents/Resources/blank.png" >/dev/null
  /usr/libexec/PlistBuddy -c "Add :NSDockTilePlugIn string DateTile.docktileplugin" "$1/Contents/Info.plist"
  if [ -n "$APP_SIGN" ]; then
    codesign --force --options runtime --timestamp --sign "$APP_SIGN" "$plug"
  else
    codesign --force --sign - "$plug"
  fi
}

APP_SIGN=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)
PKG_SIGN=$(security find-identity -v -p basic | sed -n 's/.*"\(Developer ID Installer:[^"]*\)".*/\1/p' | head -1)
if [ $RELEASE = 1 ]; then
  if [ -z "$APP_SIGN" ] || [ -z "$PKG_SIGN" ]; then
    echo "ERROR: --release needs Developer ID Application and Developer ID Installer certificates"; exit 1
  fi
  xcrun notarytool history --keychain-profile notary >/dev/null 2>&1 || {
    echo "ERROR: no 'notary' keychain profile (xcrun notarytool store-credentials notary ...)"; exit 1; }
  echo "Signing with: $APP_SIGN / $PKG_SIGN"
fi

bundle() {  # role, then self: name exec id scheme icon, then sibling: name id scheme, then output dir
  local svc=$1 name=$2 exe=$3 id=$4 scheme=$5 icon=$6 sibname=$7 sibid=$8 sibscheme=$9 dir=${10}
  local app="$dir/$name.app"
  local updates=$UPDATES; [ "$svc" = calendar ] && updates=false   # the calendar app is kept current by Mailroom
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp build/obj/app "$app/Contents/MacOS/$exe"
  sed -e "s/__ID__/$id/g" -e "s/__NAME__/$name/g" -e "s/__EXEC__/$exe/g" -e "s/__SERVICE__/$svc/g" \
      -e "s/__SCHEME__/$scheme/g" -e "s/__SIBNAME__/$sibname/g" -e "s/__SIBID__/$sibid/g" \
      -e "s/__SIBSCHEME__/$sibscheme/g" -e "s/__SUITE__/$SUITE/g" -e "s/__VERSION__/$VERSION/g" \
      -e "s/__BUILD__/$BUILD/g" -e "s/__UPDATES__/$updates/g" -e "s/__ICON__/$icon/g" -e "s/__SEPARATE__/$SEPARATE/g" Resources/Info.plist > "$app/Contents/Info.plist"
  make_icns "$icon"
  cp "build/icons/$icon.icns" "$app/Contents/Resources/AppIcon.icns"
  if [ "$svc" = calendar ]; then dock_tile "$app" "$id" "$icon"; fi
  if [ -n "$APP_SIGN" ]; then
    codesign --force --options runtime --timestamp --entitlements Resources/App.entitlements --sign "$APP_SIGN" "$app"
  else
    codesign --force --sign - --identifier "$id" "$app"
  fi
}
# Calendar app first (signed), then embedded in the mail app before the mail app is signed.
bundle calendar "${CAL[@]}"  "${MAIL[0]}" "${MAIL[2]}" "${MAIL[3]}" "$OUT"
EMBED="$OUT/${MAIL[0]}.app/Contents/Helpers"   # a nested-code location codesign seals as code
mkdir -p "$EMBED"
ditto "$OUT/${CAL[0]}.app" "$EMBED/${CAL[0]}.app"
bundle mail     "${MAIL[@]}" "${CAL[0]}"  "${CAL[2]}"  "${CAL[3]}" "$OUT"
echo "Built $FLAVOR $VERSION ($BUILD) in $OUT"

if [ $INSTALL = 1 ]; then
  # /Applications when it's writable (it is for admin users), so the apps show up in the Applications
  # folder and Launchpad; ~/Applications otherwise.
  APPDIR=/Applications; [ -w /Applications ] || APPDIR="$HOME/Applications"
  mkdir -p "$APPDIR"
  INSTALL_LIST=("${MAIL[0]}:${MAIL[1]}")
  # The personal copies used to be "Gmail" and "Google Calendar": quit and delete those. Deleted, not
  # trashed: cleanup tools that watch the Trash (AppCleaner's SmartDelete) also trash the app's data
  # (sign-ins, settings), and these copies share their app IDs, and so their data, with the new ones.
  if [ $FLAVOR = personal ]; then
    olds=("Gmail:Gmail" "Google Calendar:GoogleCalendar")
    # Copies left in ~/Applications by earlier installs would show up twice once these live in /Applications.
    [ "$APPDIR" != "$HOME/Applications" ] && olds+=("Mailroom:Mailroom" "Dayroom:Dayroom")
    for old in "${olds[@]}"; do
      oname="${old%%:*}"; oexe="${old#*:}"; opath="$HOME/Applications/$oname.app"
      [ -d "$opath" ] || continue
      osascript -e "tell application \"$opath\" to quit" 2>/dev/null || true
      sleep 1; pkill -x "$oexe" 2>/dev/null || true
      rm -rf "$opath"
      echo "Removed old $oname.app"
    done
  fi
  # Personal flavor keeps its standalone calendar app installed; public Mailroom installs Dayroom on request.
  [ $FLAVOR = personal ] && INSTALL_LIST+=("${CAL[0]}:${CAL[1]}")
  for pair in "${INSTALL_LIST[@]}"; do
    name="${pair%%:*}"; exe="${pair#*:}"; dest="$APPDIR/$name.app"
    [ $RUN = 1 ] && { pkill -x "$exe" 2>/dev/null || true; sleep 0.5; }
    rm -rf "$dest"
    ditto "$OUT/$name.app" "$dest"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$dest"
    echo "Installed: $dest"
    [ $RUN = 1 ] && open "$dest"
  done
fi

if [ $RELEASE = 1 ]; then
  ROOT=build/pkgroot; mkdir -p "$ROOT" dist
  ditto "$OUT/${MAIL[0]}.app" "$ROOT/${MAIL[0]}.app"
  pkgbuild --analyze --root "$ROOT" build/components.plist >/dev/null
  n=$(/usr/libexec/PlistBuddy -c "Print" build/components.plist | grep -c "BundleIsRelocatable")
  for ((i=0; i<n; i++)); do /usr/libexec/PlistBuddy -c "Set :$i:BundleIsRelocatable false" build/components.plist; done
  pkgbuild --root "$ROOT" --component-plist build/components.plist --install-location /Applications \
    --identifier com.hersheyg.mailroom.app --version "$VERSION" --scripts Installer/scripts build/apps.pkg >/dev/null
  sed "s/__VERSION__/$VERSION/g" Installer/distribution.xml > build/distribution.xml
  PKG="dist/Mailroom.pkg"
  rm -f "$PKG"
  productbuild --distribution build/distribution.xml --resources Installer/resources --package-path build \
    --sign "$PKG_SIGN" --timestamp "$PKG"
  OUTPUT=$(xcrun notarytool submit "$PKG" --keychain-profile notary --wait 2>&1); echo "$OUTPUT"
  echo "$OUTPUT" | grep -q "status: Accepted" || { echo "ERROR: notarization failed"; exit 1; }
  xcrun stapler staple "$PKG"
  spctl -a -vv -t install "$PKG"
  shasum -a 256 "$PKG"
  echo "Release: $PKG"
fi
