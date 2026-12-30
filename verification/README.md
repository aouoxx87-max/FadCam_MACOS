# Build the macOS receiver from this checkout

On Apple Silicon use the macOS SDK and Swift 6.1.2 (CLT SDK 15.5 or compatible Xcode), Python 3 and official Go 1.26.12 darwin/arm64. Go archive SHA-256: `8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d` ([official downloads](https://go.dev/dl/)). No Android SDK, private configuration, external native archives or signing account required. Run in the repository root, not the Swift package directory. Start with a new external directory each time:

```sh
export W=$(mktemp -d) GO=/absolute/path/to/go/bin/go
export GOENV=off GOTOOLCHAIN=local GOWORK=off GOMODCACHE="$W/gomod" GOCACHE="$W/gocache"
export FADCAST_MEDIA_MODE=screen          # or probe, for bars only
OUT="$W/native" sh native/pionprobe/build.sh
LIBOUT="$W/native" LAB_OUT="$W/linked" bash verification/lab-build.sh compile-mac
```

This compiles an arm64 Go archive and links a macOS 14+ Mach-O. It does **not** package or run it. Public Pion v4 dependencies are pinned in `go.mod`/`go.sum`; the build verifies upstream sources before applying a digest-checked, deny-only `stdnet` overlay in fresh scratch. Never disable the Go checksum database or linker checks. SwiftPM uses the checked-in `Package.resolved` with automatic resolution disabled. Dependencies retain their upstream licenses; review their notices before any distribution. Plain `swift build --package-path macos/FadCastReceiver --disable-automatic-resolution` or the `FadCastReceiver` Xcode scheme compiles the standard app without either internal media ABI. Discovery/pairing is not a grant.

**Independent verification only:** use `swift test --package-path macos/FadCastReceiver --scratch-path "$W/tests" --disable-automatic-resolution` with an Xcode toolchain supplying XCTest, and `"$GO" -C native/pionprobe test -mod=readonly ./...`. Check pairing/resume vectors, refused socket alternatives, stale grants and `ScreenFormatTests.testNegotiatedFormatAdmission`: e.g. 720p15 at 16 fps must be rejected without changing the pending revision or display. `probe` and `screen` are separate builds, not a runtime selector. See the [wire contract](../protocol/cast/v1/media.md).

For a separately authorized local package, use fresh `LAB_OUT`, the matching `LIBOUT` and mode, and `bash verification/lab-build.sh app`. Default local signing is ad hoc (`CAST_MAC_IDENTITY=-`); the only permitted alternative is a locally available Apple Development identity. No distribution keys, notarization or remote signing. Screen ID is `org.fadcam.lab.screen.receiver`, synthetic ID `org.fadcam.lab.receiver`. Code signing, entitlements, TCC, physical Wi-Fi/hotspot routes and presentation of a real frame require independent verification; compile/link alone proves none of them.
