#!/bin/bash

# Build and package Cortland.app for macOS

set -e

echo "Checking for Metal Toolchain..."

if ! xcrun metal --version >/dev/null 2>&1; then
  echo "⚙️  Metal Toolchain missing — downloading..."
  xcodebuild -downloadComponent MetalToolchain
fi

# The Metal Toolchain mounts at a path with a random suffix that changes on
# every remount (reboot, toolchain update). The swiftbuild backend caches the
# full compiler path in its build description, so a remount leaves it pointing
# at a path that no longer exists. Drop any description with a stale path.
METAL_PATH="$(xcrun -f metal)"
for manifest in .build/out/Intermediates.noindex/XCBuildData/*.xcbuilddata/manifest.json; do
  [ -f "$manifest" ] || continue
  if grep -q "MetalToolchain" "$manifest" && ! grep -qF "$METAL_PATH" "$manifest"; then
    echo "⚙️  Metal Toolchain moved, discarding stale build description..."
    rm -rf "$(dirname "$manifest")"
  fi
done

echo "🔨 Building Cortland..."

# Build the Swift package
swift build --configuration release

# Create app bundle structure
APP_NAME="Cortland"
BUNDLE_NAME="${APP_NAME}.app"
BUILD_DIR="build"

echo "📦 Creating app bundle structure..."

# Clean and create bundle directory
rm -rf "${BUILD_DIR}/${BUNDLE_NAME}"
mkdir -p "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS"
mkdir -p "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Resources"
mkdir -p "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Frameworks"

# Copy executable
echo "📋 Copying executable..."
cp ".build/release/${APP_NAME}" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/${APP_NAME}"

# Copy Info.plist. A release keeps its CFBundleVersion, the number Sparkle
# compares (docs/release.md). Any other build is stamped with the git commit
# (plus a timestamp when dirty) so each one has a distinct DaemonBuild.id and
# reopening Cortland triggers live `cortlandd --takeover` keeping all sessions.
echo "📋 Copying Info.plist..."
cp "Info.plist" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Info.plist"
if [ "${RELEASE:-0}" != "1" ]; then
    BUILD_ID="$(git rev-parse --short HEAD 2>/dev/null || echo dev)"
    if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
        BUILD_ID="${BUILD_ID}-$(date +%Y%m%d%H%M%S)"
    fi
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_ID}" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Info.plist"
    # Sparkle usually ranks a commit hash below a release number, so it must not
    # install a release over this build by itself. Checks go on, and offer only a
    # release with a higher CFBundleShortVersionString (SoftwareUpdater.swift).
    /usr/libexec/PlistBuddy -c "Add :SUAllowsAutomaticUpdates bool false" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Info.plist"
    echo "🏷️  Stamped CFBundleVersion: ${BUILD_ID}"
fi

# Embed Sparkle. SwiftPM links the XCFramework but does not embed it, so the
# framework is copied in by hand; ditto (not cp) because the framework is a
# versioned bundle held together by symlinks. The main binary already carries
# an @loader_path/../Frameworks rpath (see Package.swift) so it resolves here.
echo "📋 Embedding Sparkle.framework..."
SPARKLE_FRAMEWORK=".build/release/Sparkle.framework"
if [ ! -d "${SPARKLE_FRAMEWORK}" ]; then
    echo "❌ ${SPARKLE_FRAMEWORK} not found — run swift build --configuration release first."
    exit 1
fi
rm -rf "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Frameworks/Sparkle.framework"
ditto "${SPARKLE_FRAMEWORK}" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Frameworks/Sparkle.framework"

# Copy app icon
echo "🎨 Copying app icon..."
if [ -f "Resources/icon.png" ]; then
    # Create iconset from PNG
    ICONSET_DIR="${BUILD_DIR}/AppIcon.iconset"
    mkdir -p "${ICONSET_DIR}"

    # Generate different sizes for iconset
    sips -z 16 16 Resources/icon.png --out "${ICONSET_DIR}/icon_16x16.png" 2>/dev/null
    sips -z 32 32 Resources/icon.png --out "${ICONSET_DIR}/icon_16x16@2x.png" 2>/dev/null
    sips -z 32 32 Resources/icon.png --out "${ICONSET_DIR}/icon_32x32.png" 2>/dev/null
    sips -z 64 64 Resources/icon.png --out "${ICONSET_DIR}/icon_32x32@2x.png" 2>/dev/null
    sips -z 128 128 Resources/icon.png --out "${ICONSET_DIR}/icon_128x128.png" 2>/dev/null
    sips -z 256 256 Resources/icon.png --out "${ICONSET_DIR}/icon_128x128@2x.png" 2>/dev/null
    sips -z 256 256 Resources/icon.png --out "${ICONSET_DIR}/icon_256x256.png" 2>/dev/null
    sips -z 512 512 Resources/icon.png --out "${ICONSET_DIR}/icon_256x256@2x.png" 2>/dev/null
    sips -z 512 512 Resources/icon.png --out "${ICONSET_DIR}/icon_512x512.png" 2>/dev/null
    cp Resources/icon.png "${ICONSET_DIR}/icon_512x512@2x.png" 2>/dev/null

    # Convert to icns
    iconutil -c icns "${ICONSET_DIR}" -o "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Resources/AppIcon.icns"
    rm -rf "${ICONSET_DIR}"
    echo "✅ Icon created from Resources/icon.png"
else
    echo "⚠️  Warning: Resources/icon.png not found"
fi

# Set executable permissions
chmod +x "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/${APP_NAME}"

# Sign with a stable identity so macOS keeps TCC (folder/app access) grants
# across rebuilds. Without this the app is ad-hoc signed and its cdhash
# changes every build, so macOS re-prompts for every permission.
# Run ./scripts/create-signing-cert.sh once to create the identity.
#
# RELEASE=1 switches to the Developer ID identity with secure timestamps,
# which notarization requires (see scripts/notarize.sh for the next step).
#
# The hardened runtime is a notarization requirement, and it is deliberately
# NOT used for dev builds: it turns on library validation, which demands that
# every embedded library carry the same Team ID as the app. Developer ID
# supplies one; the self-signed dev identity has none, so a hardened dev build
# cannot load Sparkle.framework at all — dyld kills it at launch with
# "mapping process and mapped file (non-platform) have different Team IDs".
# TCC grants key on the designated requirement (identity plus bundle ID), which
# these flags do not change, so they still survive a rebuild.
if [ "${RELEASE:-0}" = "1" ]; then
    SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: TRAVIS KEITH RODGERS (2UWZ923R8C)}"
    TIMESTAMP_FLAG="--timestamp"
    RUNTIME_FLAG="--options runtime"
else
    # Still "Sidekick Dev" after the Cortland rename — the whole point of this
    # identity is a cdhash that outlives rebuilds, and renaming it would drop
    # every TCC grant it holds.
    SIGN_IDENTITY="${SIGN_IDENTITY:-Sidekick Dev}"
    TIMESTAMP_FLAG=""
    RUNTIME_FLAG=""
fi

# Create cortland-ctl CLI tool in bundle
echo "📋 Adding cortland-ctl CLI..."
cp ".build/release/cortland-ctl" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortland-ctl"
chmod +x "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortland-ctl"

# Create cortland-agent-status CLI tool in bundle
echo "📋 Adding cortland-agent-status CLI..."
cp ".build/release/cortland-agent-status" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortland-agent-status"
chmod +x "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortland-agent-status"

# Create cortland-telemetry helper in bundle (Stop-hook token/cost reporter)
echo "📋 Adding cortland-telemetry helper..."
cp ".build/release/cortland-telemetry" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortland-telemetry"
chmod +x "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortland-telemetry"

# Create cortlandd daemon in bundle (keeps PTY sessions alive across app quits)
echo "📋 Adding cortlandd daemon..."
cp ".build/release/cortlandd" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortlandd"
chmod +x "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortlandd"

# Create the cortland-api helper in bundle (the control socket over HTTP, for
# the person's other devices on Tailscale)
echo "📋 Adding cortland-api helper..."
cp ".build/release/cortland-api" "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortland-api"
chmod +x "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/cortland-api"

# Bundle the cortland-panes agent skill (must land before the signing step
# below, which seals Contents/Resources). Preferences -> Agents installs it into
# ~/.claude/skills etc. from here, and InstalledSkillRefresher re-syncs it on
# every launch — so an app-only user, with no repo and no scripts, still gets
# the skill their agents read, and still gets it updated.
echo "📋 Adding cortland-panes skill..."
SKILL_SOURCE=".claude/skills/cortland-panes"
SKILL_DEST="${BUILD_DIR}/${BUNDLE_NAME}/Contents/Resources/skills/cortland-panes"
mkdir -p "${SKILL_DEST}/agents"
cp "${SKILL_SOURCE}/SKILL.md" "${SKILL_DEST}/SKILL.md"
cp "${SKILL_SOURCE}/agents/openai.yaml" "${SKILL_DEST}/agents/openai.yaml"

# The delegate skill ([skills] delegate, on by default, Preferences -> Agents).
# Installed beside cortland-panes; InstalledSkillRefresher keeps marked copies current.
echo "📋 Adding delegate skill..."
DELEGATE_SOURCE=".claude/skills/delegate"
DELEGATE_DEST="${BUILD_DIR}/${BUNDLE_NAME}/Contents/Resources/skills/delegate"
mkdir -p "${DELEGATE_DEST}/agents"
cp "${DELEGATE_SOURCE}/SKILL.md" "${DELEGATE_DEST}/SKILL.md"
cp "${DELEGATE_SOURCE}/agents/openai.yaml" "${DELEGATE_DEST}/agents/openai.yaml"

# The second-opinion skill ([skills] second-opinion, on by default,
# Preferences -> Agents). Installed and kept current the same way as delegate.
echo "📋 Adding second-opinion skill..."
SECOND_OPINION_SOURCE=".claude/skills/second-opinion"
SECOND_OPINION_DEST="${BUILD_DIR}/${BUNDLE_NAME}/Contents/Resources/skills/second-opinion"
mkdir -p "${SECOND_OPINION_DEST}/agents"
cp "${SECOND_OPINION_SOURCE}/SKILL.md" "${SECOND_OPINION_DEST}/SKILL.md"
cp "${SECOND_OPINION_SOURCE}/agents/openai.yaml" "${SECOND_OPINION_DEST}/agents/openai.yaml"

# The cortland-queue skill: always installed beside cortland-panes, and
# InstalledSkillRefresher keeps it current, as on Linux.
echo "📋 Adding cortland-queue skill..."
QUEUE_SOURCE=".claude/skills/cortland-queue"
QUEUE_DEST="${BUILD_DIR}/${BUNDLE_NAME}/Contents/Resources/skills/cortland-queue"
mkdir -p "${QUEUE_DEST}/agents"
cp "${QUEUE_SOURCE}/SKILL.md" "${QUEUE_DEST}/SKILL.md"
cp "${QUEUE_SOURCE}/agents/openai.yaml" "${QUEUE_DEST}/agents/openai.yaml"

# Code-sign the bundle (helpers first, main app last) with a stable identity.
if security find-identity -p codesigning -v 2>/dev/null | grep -q "${SIGN_IDENTITY}"; then
    echo "🔏 Signing with '${SIGN_IDENTITY}'..."
    # Sparkle arrives signed by the Sparkle project, so re-sign it with our
    # identity, innermost first. Its helpers keep their own entitlements
    # (--preserve-metadata) rather than inheriting Cortland's: Autoupdate
    # carries a Sparkle application-identifier that is not ours to rewrite.
    SPARKLE_VERSION_DIR="${BUILD_DIR}/${BUNDLE_NAME}/Contents/Frameworks/Sparkle.framework/Versions/B"
    for SPARKLE_PART in \
        "XPCServices/Downloader.xpc" \
        "XPCServices/Installer.xpc" \
        "Autoupdate" \
        "Updater.app"; do
        if [ -e "${SPARKLE_VERSION_DIR}/${SPARKLE_PART}" ]; then
            codesign --force ${RUNTIME_FLAG} ${TIMESTAMP_FLAG} \
                --preserve-metadata=entitlements \
                --sign "${SIGN_IDENTITY}" \
                "${SPARKLE_VERSION_DIR}/${SPARKLE_PART}"
        fi
    done
    codesign --force ${RUNTIME_FLAG} ${TIMESTAMP_FLAG} \
        --sign "${SIGN_IDENTITY}" \
        "${BUILD_DIR}/${BUNDLE_NAME}/Contents/Frameworks/Sparkle.framework"

    for HELPER in cortland-ctl cortland-agent-status cortland-telemetry cortlandd cortland-api; do
        codesign --force ${RUNTIME_FLAG} ${TIMESTAMP_FLAG} \
            --entitlements Cortland.entitlements \
            --sign "${SIGN_IDENTITY}" \
            "${BUILD_DIR}/${BUNDLE_NAME}/Contents/MacOS/${HELPER}"
    done
    codesign --force ${RUNTIME_FLAG} ${TIMESTAMP_FLAG} \
        --entitlements Cortland.entitlements \
        --sign "${SIGN_IDENTITY}" \
        "${BUILD_DIR}/${BUNDLE_NAME}"
    codesign --verify --deep --strict --verbose=2 "${BUILD_DIR}/${BUNDLE_NAME}"
    echo "✅ Signed. TCC grants will persist across rebuilds."
elif [ "${RELEASE:-0}" = "1" ]; then
    echo "❌ RELEASE=1 but signing identity '${SIGN_IDENTITY}' is not in the keychain."
    exit 1
else
    echo "⚠️  No '${SIGN_IDENTITY}' identity found — app is ad-hoc signed and macOS"
    echo "    will re-prompt for folder/app access on every rebuild."
    echo "    Fix once with: ./scripts/create-signing-cert.sh"
fi

# Zip for handing to another Mac. scp/USB transfers skip the quarantine
# flag entirely; browser/AirDrop transfers need right-click -> Open (or
# System Settings -> Privacy & Security -> Open Anyway) on first launch.
echo "📦 Creating distribution zip..."
ditto -c -k --keepParent "${BUILD_DIR}/${BUNDLE_NAME}" "${BUILD_DIR}/Cortland.zip"

# DMG for the standard drag-to-Applications install experience. Built from a
# staging dir so the mounted volume shows the app next to an Applications
# shortcut, same layout as most macOS app installers.
echo "💿 Creating distribution DMG..."
DMG_STAGING="${BUILD_DIR}/dmg-staging"
rm -rf "${DMG_STAGING}"
mkdir -p "${DMG_STAGING}"
cp -R "${BUILD_DIR}/${BUNDLE_NAME}" "${DMG_STAGING}/${BUNDLE_NAME}"
ln -s /Applications "${DMG_STAGING}/Applications"
rm -f "${BUILD_DIR}/Cortland.dmg"
hdiutil create -volname "${APP_NAME}" -srcfolder "${DMG_STAGING}" -ov -format UDZO "${BUILD_DIR}/Cortland.dmg"
rm -rf "${DMG_STAGING}"

# Release DMGs get their own Developer ID signature so Gatekeeper can vouch
# for the container, not just the app inside it.
if [ "${RELEASE:-0}" = "1" ]; then
    echo "🔏 Signing DMG..."
    codesign --sign "${SIGN_IDENTITY}" --timestamp "${BUILD_DIR}/Cortland.dmg"
fi

echo "✅ App bundle created at: ${BUILD_DIR}/${BUNDLE_NAME}"
echo "✅ Distribution DMG at:   ${BUILD_DIR}/Cortland.dmg"
echo "✅ Distribution zip at:   ${BUILD_DIR}/Cortland.zip"
echo ""
echo "📱 To install:"
echo "   open ${BUILD_DIR}/Cortland.dmg   # then drag Cortland to Applications"
echo "   # or, without the DMG:"
echo "   ./install.sh"
echo ""
echo "🚀 To run:"
echo "   open ${BUILD_DIR}/${BUNDLE_NAME}"
echo "   # or"
echo "   /Applications/${BUNDLE_NAME}/Contents/MacOS/${APP_NAME}"
echo ""
echo "🛠️  To add CLI tools to PATH:"
echo "   ln -sf /Applications/${BUNDLE_NAME}/Contents/MacOS/cortland-ctl /usr/local/bin/cortland-ctl"
echo "   ln -sf /Applications/${BUNDLE_NAME}/Contents/MacOS/cortland-agent-status /usr/local/bin/cortland-agent-status"
