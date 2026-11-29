#!/bin/zsh
set -euo pipefail
DIR="${0:A:h}"
FINAL_APP="$DIR/UpdateAll.app"

# Assemble + codesign the bundle in a temp dir OUTSIDE the source tree. The
# source tree lives under a cloud file-provider that stamps
# com.apple.FinderInfo / com.apple.fileprovider attributes onto the bundle,
# which `xattr -rc` can't fully strip and which codesign rejects as
# "resource fork, Finder information, or similar detritus". Building in /tmp
# sidesteps that entirely; we copy the signed bundle into place at the end.
_BUILD_DIR=$(mktemp -d)
trap 'rm -rf "$_BUILD_DIR"' EXIT
APP="$_BUILD_DIR/UpdateAll.app"

echo "Building UpdateAll.app..."
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"

# Build version info — stamped into Info.plist below.
#   CFBundleShortVersionString: human-readable (free-form).
#   CFBundleVersion:            integer-tuple (macOS uses internally).
# Falls back to "dev"/"0" when not in a git checkout (e.g. unzipped tarball).
COMMIT=$(cd "$DIR" 2>/dev/null && git rev-parse --short HEAD 2>/dev/null || echo "dev")
COMMIT_COUNT=$(cd "$DIR" 2>/dev/null && git rev-list --count HEAD 2>/dev/null || echo "0")
# Version model (same as the Windows twin, via GitVersion):
#   HEAD is exactly a release tag  -> 1.4.8            official release
#   commits after that tag         -> 1.4.9-preview.3  unreleased build
#
# A preview belongs to the version it is heading *towards*, not the one it
# followed — 1.4.8 is followed by 1.4.9-preview.N, then by the 1.4.9 release.
# Naming an unreleased build "1.4.8-preview" would claim it comes *before* 1.4.8,
# when it comes after.
# Refresh tags first. The release tag is created by CI, so a local checkout
# that hasn't fetched still thinks the previous release is the latest — and then
# stamps a build as a preview of a version that already shipped. Quiet, short
# timeout, and failure is fine: offline just means we use what we have.
# No `timeout` on a stock macOS, so bound a stalled fetch with git's own
# low-speed limits rather than a command that isn't there — which would
# fail instantly and, behind `|| true`, never fetch at all.
(cd "$DIR" 2>/dev/null && GIT_TERMINAL_PROMPT=0 \
   GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=10 \
   git fetch --tags --quiet 2>/dev/null) || true
TAG=$(cd "$DIR" 2>/dev/null && git describe --tags --abbrev=0 2>/dev/null || echo "v0.0.0")
BUILD_TIME=$(date '+%Y-%m-%d %H:%M')

if (cd "$DIR" 2>/dev/null && git describe --exact-match --tags HEAD >/dev/null 2>&1); then
    # Sitting on the tag: that IS the release version. Taken straight from the
    # tag rather than from GitVersion, which can't read a detached HEAD (no
    # branch to match its config against) and returns "--no-branch-" instead.
    VERSION="${TAG#v}"
elif command -v gitversion >/dev/null 2>&1; then
    # GitVersion 7 (brew upgraded to 7.0.1 on 2026-11-24) rewrote the CLI:
    # `--output json --show-variable SemVer` replaced `/showvariable SemVer`,
    # and it refuses a v6 GitVersion.yml outright ("Run 'gitversion config
    # migrate'"). Under `set -e` the failing command substitution killed the
    # whole build before the fallback below could run — a version helper
    # changing its flags must never stop the app from building. Try both
    # spellings, accept only something that looks like a version, and let the
    # tag-based fallback handle every other outcome.
    _gv() { (cd "$DIR" && gitversion "$@" 2>/dev/null) | tail -1 \
            | grep -E '^[0-9]+\.[0-9]+\.[0-9]+' || true; }
    VERSION=$(_gv --output json --show-variable SemVer)
    [[ -n "$VERSION" ]] || VERSION=$(_gv /showvariable SemVer)
fi
if [[ -z "${VERSION:-}" || "$VERSION" == *"no-branch"* ]]; then
    # No GitVersion (or it couldn't tell): bump the patch by hand and count the
    # commits since the tag, which is what GitVersion would have done.
    AHEAD=$(cd "$DIR" 2>/dev/null && git rev-list --count "$TAG"..HEAD 2>/dev/null || echo "0")
    _base="${TAG#v}"
    _maj="${_base%%.*}"; _rest="${_base#*.}"; _min="${_rest%%.*}"; _pat="${_rest#*.}"
    VERSION="${_maj}.${_min}.$((_pat + 1))-preview.${AHEAD}"
fi
SHORT_VERSION="$VERSION ($COMMIT, $BUILD_TIME)"
BUILD_VERSION="$COMMIT_COUNT"
echo "  version: $SHORT_VERSION   (build $BUILD_VERSION)"

# Build a universal binary so the .app runs on both Intel and Apple Silicon.
# CI runs on macos-latest (Apple Silicon) and would otherwise ship an arm64-
# only binary that Intel Macs refuse with "not supported on this Mac".
# Targeting macOS 13 (Ventura). It was 11, but the toolchain that ships the
# macOS 27 SDK no longer carries x86_64 slices of Swift's back-deployment shims
# (swiftCompatibility56, swiftCompatibilityConcurrency), which anything older
# than 12.3 links against — so the Intel half of the universal binary stopped
# linking. 13 is the first target that builds clean on both arches.
# All app sources live under Sources/ (recursively — Core/, Tools/, UI/, App/).
# Compiled together as one module (so main.swift is the single top-level-code
# file). make-icon.swift is NOT here — it's a standalone script run below.
SOURCES=( "$DIR"/Sources/**/*.swift(.N) )
swiftc -target x86_64-apple-macos13 -O -framework AppKit -framework Foundation \
    -o "$APP/Contents/MacOS/UpdateAll.x86_64" "${SOURCES[@]}"
swiftc -target arm64-apple-macos13   -O -framework AppKit -framework Foundation \
    -o "$APP/Contents/MacOS/UpdateAll.arm64"  "${SOURCES[@]}"
lipo -create \
    "$APP/Contents/MacOS/UpdateAll.x86_64" \
    "$APP/Contents/MacOS/UpdateAll.arm64" \
    -output "$APP/Contents/MacOS/UpdateAll"
rm "$APP/Contents/MacOS/UpdateAll.x86_64" "$APP/Contents/MacOS/UpdateAll.arm64"

# bundle features.sh (sudo / Touch ID / sudoers management — osascript/authopen).
# All other logic is now native Swift; no Python bridges or update-all*.sh.
cp "$DIR/features.sh" "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/features.sh"
# features.sh delegates its codesign actions to this one
cp "$DIR/signing-identity.sh" "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/signing-identity.sh"

# regenerate icon if missing, then bundle
if [[ ! -f "$DIR/AppIcon.icns" ]]; then
    swift "$DIR/make-icon.swift" "$DIR"
fi
cp "$DIR/AppIcon.icns" "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>UpdateAll</string>
    <key>CFBundleIdentifier</key><string>com.gupfe-priv-dev.update-all</string>
    <key>CFBundleName</key><string>Update All</string>
    <key>CFBundleShortVersionString</key><string>$SHORT_VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_VERSION</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

xattr -rc "$APP"
# Sign with the local identity when one exists, ad-hoc otherwise.
#
# This is what decides whether the App Management grant survives a rebuild.
# An ad-hoc signature identifies the app by its code hash, which changes on
# every build, so macOS treats each build as a different app and revokes the
# grant. A certificate gives a stable designated requirement, so the grant
# sticks. Set one up in the app: Settings -> System Access -> Code signing.
CODESIGN_CN="UpdateAll Local Signing"
# CODESIGN_KEYCHAIN lets CI point at a keychain it created for the job; empty
# locally, where the identity lives in the login keychain.
_kc=( ${CODESIGN_KEYCHAIN:+"$CODESIGN_KEYCHAIN"} )
# -v (valid) is required, not optional: codesign refuses an identity whose
# certificate is not trusted for code signing — it reports "no identity found"
# even when `find-identity` without -v lists it as (CSSMERR_TP_NOT_TRUSTED).
# Verified on a throwaway identity this Mac had never seen. Whoever prepares
# the keychain owns the trust; see the release workflow.
#
# Matched on the SHA-1 rather than the name so the keychain argument decides
# which identity is used when several carry the same common name.
SIGN_SHA=$(security find-identity -v -p codesigning "${_kc[@]}" 2>/dev/null \
           | awk -v cn="$CODESIGN_CN" '$0 ~ cn {print $2; exit}')
if [[ -n "$SIGN_SHA" ]]; then
    SIGN_ID="$SIGN_SHA"
    STABLE_SIGNATURE=1
    echo "  signing with: $CODESIGN_CN (stable)"
else
    SIGN_ID="-"
    STABLE_SIGNATURE=0
    echo "  signing with: ad-hoc (App Management will need re-granting after each build)"
fi
codesign --sign "$SIGN_ID" ${CODESIGN_KEYCHAIN:+--keychain "$CODESIGN_KEYCHAIN"} \
    --force --deep "$APP"

# Copy the signed bundle from the temp build dir into the source tree. Use
# ditto (not cp) so it doesn't drag along the source dir's FinderInfo; the
# signature was sealed in /tmp and stays valid. The file-provider may re-stamp
# com.apple.provenance on the copy, which codesign tolerates at launch.
rm -rf "$FINAL_APP"
ditto "$APP" "$FINAL_APP"

# SKIP_INSTALL=1 → CI / packaging builds skip everything below (no /Applications
# write, no tccutil) so the runner just produces a zippable .app artifact.
if [[ -z "${SKIP_INSTALL:-}" ]]; then
    # Reset macOS App Management TCC for our bundle ID. Each rebuild produces
    # a new ad-hoc signature; the prior "on" toggle in System Settings becomes
    # stale and tccd will silently deny the first cask install once it notices
    # the signature mismatch. Wiping the TCC entry forces a fresh consent
    # prompt that UpdateAll's startup probe can detect cleanly.
    # Only wipe the TCC entry for ad-hoc builds. With a stable signature the
    # existing grant still matches the new build, and resetting it would throw
    # away the very thing the certificate buys.
    if [[ "$STABLE_SIGNATURE" -eq 0 ]]; then
        tccutil reset SystemPolicyAppBundles com.gupfe-priv-dev.update-all &>/dev/null || true
    fi

    # Sync the freshly-built app to /Applications so it lives at the canonical
    # location System Settings shows when adding entries to App Management.
    INSTALLED="/Applications/UpdateAll.app"
    rm -rf "$INSTALLED"
    ditto "$APP" "$INSTALLED"
    /System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -f "$INSTALLED" >/dev/null 2>&1
    echo "Done → $FINAL_APP"
    echo "      → $INSTALLED  (installed)"
else
    echo "Done → $FINAL_APP   (SKIP_INSTALL set, /Applications untouched)"
fi
