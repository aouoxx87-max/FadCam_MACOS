#!/bin/bash
# compile-* builds production code only. apk/app are explicit independent-packager actions.
set -euo pipefail
umask 077
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
MODE=${FADCAST_MEDIA_MODE:-probe}; case $MODE in probe) NAME=fadcast_probe; FLAG=FADCAST_PION_PROBE; MACNAME="FadCast Lab Receiver"; MACEXE=FadCastLabReceiver; MC=macos;; screen) NAME=fadcast_screen; FLAG=FADCAST_SCREEN_INTERNAL; MACNAME="FadCast Screen Lab Receiver"; MACEXE=FadCastScreenReceiver; MC=macos-screen;; *) exit 2;; esac
: "${LAB_OUT:?new absolute output directory; must not already exist}" "${LIBOUT:?absolute output from native/pionprobe/build.sh}"
[[ $LAB_OUT == /* && $LIBOUT == /* && ! -e $LAB_OUT ]] || { printf '%s\n' 'Use an unused absolute LAB_OUT and an absolute LIBOUT' >&2; exit 2; }
mkdir -p "$(dirname "$LAB_OUT")"; mkdir "$LAB_OUT"
case "${1:-}" in
 compile-mac|app)
  M="$ROOT/macos/FadCastReceiver"; P="$ROOT/native/pionprobe/platform"; PLIST="$ROOT/verification/$MC/Info.plist"
  A="$LIBOUT/lib${NAME}.a"; SDK=$(xcrun --sdk macosx --show-sdk-path); SWIFT=$(xcrun --find swift); S="$LAB_OUT/swift-build"
  cmd=("$SWIFT" build --package-path "$M" --scratch-path "$S" --disable-automatic-resolution --disable-dependency-cache --sdk "$SDK" --triple arm64-apple-macosx14.0 -c debug --product FadCastProbeReceiver -j 4 -Xswiftc "-D$FLAG" -Xswiftc -I -Xswiftc "$P" -Xlinker "$A" -Xlinker -lresolv -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$PLIST")
  "${cmd[@]}"
  B=$("$SWIFT" build --package-path "$M" --scratch-path "$S" --triple arm64-apple-macosx14.0 -c debug --show-bin-path)
  cp "$B/FadCastProbeReceiver" "$LAB_OUT/$MACEXE"
  if [[ $1 == app ]]; then
    id=${CAST_MAC_IDENTITY:--}; case "$id" in -|'Apple Development: '*) ;; *) printf '%s\n' 'Use ad hoc or a local Apple Development identity, never a distribution key' >&2; exit 2;; esac
    app="$LAB_OUT/$MACNAME.app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$PLIST" "$app/Contents/Info.plist"; cp "$LAB_OUT/$MACEXE" "$app/Contents/MacOS/$MACEXE"; chmod 755 "$app/Contents/MacOS/$MACEXE"
    shopt -s nullglob; for res in "$B"/*.bundle; do /usr/bin/ditto "$res" "$app/Contents/Resources/${res##*/}"; done
    /usr/bin/codesign --force --sign "$id" --timestamp=none --entitlements "$ROOT/verification/$MC/lab.entitlements" "$app"
  fi;;
 *) printf '%s\n' 'Usage: lab-build.sh compile-mac|app' >&2; exit 2;;
esac
