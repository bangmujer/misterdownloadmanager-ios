# Building

## Requirements

- A Mac with Xcode 16 or later (`project.yml` sets `xcodeVersion: "16.0"`).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (installed via Homebrew).
- The project is generated from `project.yml` — there is no checked-in `.xcodeproj`. Targets: `MJRBrowser` (iOS app, iOS 16.0+), `MJRBrowserMac` (Mac Catalyst), `MJRBrowserNative` (native macOS app, AppKit + CEF, macOS 14.0+), `MJRBrowserLiveActivity` (Live Activity extension, iOS 16.1), `MJRBrowserTests`.
- SwiftPM dependencies (resolved by Xcode): ZIPFoundation and YouTubeKit (pinned revision — do not change the pin; the v2.8.0 tag breaks compilation).

## Local build

```sh
brew install xcodegen
xcodegen generate
```

### iOS (unsigned IPA)

```sh
xcodebuild -project MJRBrowser.xcodeproj -scheme MJRBrowser -configuration Release -sdk iphoneos -archivePath build/MJRBrowser.xcarchive archive CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
mkdir -p build/ipa/Payload
cp -R build/MJRBrowser.xcarchive/Products/Applications/*.app build/ipa/Payload/
(cd build/ipa && zip -qr mjrbrowser-unsigned.ipa Payload)
```

No signing identity is required or used. The `.app` inside the archive is packaged into the IPA the same way the CI workflow does it (`Payload/` + zip).

### macOS (Universal DMG)

Archive once per architecture with `ARCHS` pinned (without the pin, both archives come out universal and the merge step cannot split them):

```sh
xcodebuild -project MJRBrowser.xcodeproj -scheme MJRBrowserMac -configuration Release -destination 'generic/platform=macOS,variant=Mac Catalyst' -archivePath build/MJRBrowser-Mac-arm64.xcarchive archive ARCHS=arm64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
xcodebuild -project MJRBrowser.xcodeproj -scheme MJRBrowserMac -configuration Release -destination 'generic/platform=macOS,variant=Mac Catalyst' -archivePath build/MJRBrowser-Mac-intel.xcarchive archive ARCHS=x86_64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

Then merge the two apps into one Universal app and package the DMG. The per-arch binaries are usually already single-arch (the `ARCHS` pin takes full effect), so `lipo -thin` fails on them — extract only when the input is a fat file, then `lipo -create`:

```sh
# copy the arm64 .app, then replace its main executable with the merged one
cp -R build/MJRBrowser-Mac-arm64.xcarchive/Products/Applications/*.app build/dmg/
# for each arch: if the binary is fat, lipo -thin <arch>; if thin, use it as-is
lipo -create /tmp/mjr-arm64 /tmp/mjr-x86_64 -output "build/dmg/MJR Browser.app/Contents/MacOS/MJR Browser"
lipo -info "build/dmg/MJR Browser.app/Contents/MacOS/MJR Browser"
hdiutil create -volname "MJR Browser" -srcfolder build/dmg -ov -format UDZO build/MJRBrowser.dmg
```

Only the main executable is universalised; the rest of the bundle is taken from the arm64 build.

## Continuous integration

Three workflows run on every push to `main` (and on manual dispatch), under a concurrency group with `cancel-in-progress: true` — a newer push cancels an older run still queued or in progress:

- `.github/workflows/build-ipa.yml` — job `build-ipa` on `macos-15`: selects the latest Xcode, installs XcodeGen, generates the project, compile-checks the `MJRBrowserMac` target, archives the `MJRBrowser` scheme, packages the unsigned IPA, uploads the `mjrbrowser-ios-unsigned-ipa` artifact (30 days), and publishes the release.
- `.github/workflows/build-mac.yml` — jobs `build-mac-arm64` (`macos-15`) and `build-mac-intel` (`macos-15-intel`) archive the `MJRBrowserMac` scheme with `ARCHS` pinned, then job `merge-dmg` downloads both archives, merges the Universal app, packages the DMG, uploads the `mjrbrowser-macos-dmg` artifact (30 days), and publishes the release.
- `.github/workflows/build-native-mac.yml` — jobs `build-native-arm64` (`macos-15`) and `build-native-intel` (`macos-15-intel`) build the `MJRBrowserNative` scheme (AppKit + CEF), then job `package-dmgs` wraps each arch's app into its own DMG (lzma/ULMO, per-arch: arm64 ~333 MB, Intel ~385 MB) and uploads the two `mjrbrowser-macos-native-*-dmg` artifacts (30 days), and publishes the release (both per-arch DMGs are uploaded to the versioned and `latest` releases).

A run queued for ~15 minutes without a macOS runner is cancelled by GitHub (job conclusion `cancelled`, run conclusion `failure`, no steps); re-trigger it from the Actions page.

## Releases

Every green push to `main` publishes two releases (never just `latest`):

- `v<version>` (version read from `MARKETING_VERSION` in `project.yml`) — stable, with all artifacts from all three workflows and the changelog for that version.
- `latest` — prerelease, rolling build from `main`, same artifacts, body pointing at the versioned release.

All published releases are on the [releases page](https://github.com/bangmujer/mjr-browser-ios-macos/releases).
Each versioned release from v1.1.9 to v1.2.0 has its own page with the
changelog for that version; v1.1.22 was never published (superseded by
v1.2.0) and versions before v1.1.9 have no GitHub release page.
v1.2.0 is published with all four files, including both native DMGs.

### Release-body template (automatic)

The publish step in all three workflows builds the release body the same way every time — no manual editing:

1. Create the release if missing (`--generate-notes` for the versioned tag).
2. Upload the workflow's asset(s) with `--clobber` to both releases.
3. Take the current version's section from `CHANGELOG.md` (the `## [x.y.z]` section) as the What's New / Fixes text. If the section is missing, a fallback line points at the Full Changelog.
4. Append the standard sections: **Downloads** (four files: IPA, Universal Catalyst DMG, and the two per-arch native DMGs), **Compatibility** (iOS 16.0+, macOS Catalyst, native macOS 14+), **Installation Notes** (unsigned IPA/DMGs, sideloading required, Tahoe `xattr -cr` for the native app), and **Full Changelog** (compare link from the previous version tag, resolved via `gh release list`).
5. Write the body with `gh release edit --notes-file` (the flag is `--notes-file`, not `--body-file`).

The `latest` body is the same template with a rolling header line instead of the changelog section. Because all three workflows write the identical template, the final body is the same regardless of which workflow finishes last.

### Release checklist (permanent rule)

Every update that adds, changes, or removes a feature must update the documentation in the same push: the new version's section in `CHANGELOG.md`, the feature list in `README.md` (and `FEATURES.md`) when behaviour changes, and the release notes follow automatically from the workflow. Documentation must never lag behind the code.
