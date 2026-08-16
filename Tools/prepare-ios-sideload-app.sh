#!/usr/bin/env bash
#
# Embed discoverable entitlements in an otherwise anonymously-built iOS app before packaging it
# for AltStore / SideStore. The ad-hoc signature is not an Apple distribution signature and is
# replaced by the user's sideloader. Its purpose is to preserve the capability request inside the
# Mach-O so AltSign can provision the matching App IDs before re-signing.
#
# The headless iOS build carries NO app extensions (no widget, no watch companion) and NO shared
# App Group — the only capability the sideloader must provision is HealthKit.
#
# Usage:
#   Tools/prepare-ios-sideload-app.sh path/to/NOOP.app

set -euo pipefail

APP="${1:?usage: $0 path/to/NOOP.app}"
[ -d "$APP" ] || { echo "no such app bundle: $APP" >&2; exit 1; }

# The headless build must not ship a leftover widget extension: there is no companion to share an
# App Group with, and an orphaned NOOPWidgets.appex would only confuse the sideloader's App ID math.
[ ! -d "$APP/PlugIns/NOOPWidgets.appex" ] || {
  echo "unexpected widget extension in a headless build: $APP/PlugIns/NOOPWidgets.appex" >&2
  exit 1
}

ENTITLEMENTS_DIR=$(mktemp -d /tmp/noop-sideload-entitlements.XXXXXX)
cleanup() {
  if [ -n "${ENTITLEMENTS_DIR:-}" ] && [ -d "$ENTITLEMENTS_DIR" ]; then
    rm -rf "$ENTITLEMENTS_DIR"
  fi
}
trap cleanup EXIT

APP_ENTITLEMENTS="$ENTITLEMENTS_DIR/app.plist"

plutil -create xml1 "$APP_ENTITLEMENTS"
plutil -insert 'com\.apple\.developer\.healthkit' -bool YES "$APP_ENTITLEMENTS"
plutil -insert 'com\.apple\.developer\.healthkit\.access' -array "$APP_ENTITLEMENTS"

# First sign every nested framework/bundle so the outer seal can be verified. Then replace the
# app signature with its target-specific entitlements.
codesign --force --deep --sign - "$APP"
codesign --force --sign - --entitlements "$APP_ENTITLEMENTS" "$APP"

SIGNED_APP_ENTITLEMENTS="$ENTITLEMENTS_DIR/signed-app.plist"
codesign -d --entitlements :- "$APP" 2>/dev/null > "$SIGNED_APP_ENTITLEMENTS"

SIGNED_HEALTHKIT=$(/usr/libexec/PlistBuddy \
  -c 'Print :com.apple.developer.healthkit' "$SIGNED_APP_ENTITLEMENTS" 2>/dev/null || echo "")

[ "$SIGNED_HEALTHKIT" = "true" ] || {
  echo "signed app lost HealthKit entitlement" >&2
  exit 1
}

codesign --verify --deep --strict "$APP"
echo "✓ sideload capability template embedded for app (HealthKit)"