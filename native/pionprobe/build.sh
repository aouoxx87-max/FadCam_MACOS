#!/bin/sh
# Production compilation/link only. Never execute either target here.
set -eu
: "${OUT:?empty artifact directory outside the source tree}" "${GO:?absolute pinned go binary}"
D=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd); case "$OUT" in /*) ;; *) exit 2;; esac
mkdir -p "$(dirname "$OUT")"; mkdir "$OUT" # refuse to overwrite
export GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=1
case "$("$GO" version)" in *' go1.26.12 darwin/arm64') ;; *) printf '%s\n' 'Expected local Go 1.26.12 darwin/arm64' >&2;exit 2;; esac
"$GO" -C "$D" mod download
CACHE=$("$GO" -C "$D" env GOMODCACHE)
OVERLAY=$(mktemp -d); trap 'chmod -R u+w "$OVERLAY"; rm -rf "$OVERLAY"' EXIT
"$GO" -C "$D" mod verify
cp "$D/go.mod" "$OVERLAY/private.mod"; cp "$D/go.sum" "$OVERLAY/private.sum"
python3 -I "$D/tools/deny_stdnet.py" "$CACHE/github.com/pion/transport/v5@v5.1.7/stdnet/net.go" "$OVERLAY"
"$GO" -C "$D" mod edit -modfile="$OVERLAY/private.mod" -replace="github.com/pion/transport/v5@v5.1.7=$OVERLAY/transport"
MODE=${FADCAST_MEDIA_MODE:-probe}; case "$MODE" in probe) NAME=fadcast_probe; TAG=fadcast_probe ;; screen) NAME=fadcast_screen; TAG=fadcast_internal ;; *) exit 2;; esac
  GOOS=darwin GOARCH=arm64 MACOSX_DEPLOYMENT_TARGET=14.0 "$GO" -C "$D" build -tags="$TAG" -buildvcs=false -modfile="$OVERLAY/private.mod" -trimpath -mod=readonly -buildmode=c-archive -o "$OUT/lib${NAME}.a" .
