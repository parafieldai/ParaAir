#!/bin/bash
# Offscreen UI check: compiles the app's presentation files with a snapshot harness,
# verifies state logic and renders PNGs. Does not launch, sign, mount or touch Keychain.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# PARAAIR_UI_PRODUCTS may point at a folder holding a StreamDriveCore.o and .swiftmodule built
# without Xcode (swiftc -wmo -emit-module), for quick UI checks.
products="${PARAAIR_UI_PRODUCTS:-$root/.build/xcode/Build/Products/Release}"
out="${1:-$root/.runtime/ui-snapshots}"
[[ -f "$products/StreamDriveCore.o" ]] || { echo "Build the app once with scripts/build-app.sh first." >&2; exit 1; }
mkdir -p "$root/.build/uiux"
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos26.0" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-cache-path "$root/.build/uiux/ModuleCache" \
  -I "$products" -I "$root/Sources/CSQLite" \
  "$root/macOS/App/BrandIconGeometry.swift" "$root/macOS/App/AirStyle.swift" "$root/macOS/App/AirScene.swift" "$root/macOS/App/AppearanceSetting.swift" "$root/macOS/App/AboutView.swift" \
  "$root/macOS/App/HomePresentation.swift" "$root/macOS/App/HomeGlance.swift" "$root/macOS/App/HomeViews.swift" "$root/macOS/App/SetupView.swift" "$root/macOS/App/SettingsView.swift" "$root/macOS/App/AddStorageSheet.swift" \
  "$root/macOS/App/ConnectionsView.swift" "$root/macOS/App/CloudAccountModel.swift" \
  "$root/macOS/App/CloudAccountSection.swift" "$root/macOS/App/CloudBillingPresentation.swift" "$root/macOS/App/CloudMembers.swift" "$root/macOS/App/CloudAgentLogins.swift" "$root/macOS/App/CloudAccountDeletion.swift" \
  "$root/macOS/App/CloudPlanViews.swift" "$root/macOS/App/DriveActivity.swift" \
  "$root/macOS/App/LoginItem.swift" "$root/macOS/App/RecoverDrivePrompt.swift" "$root/macOS/App/ChangesReview.swift" \
  "$root/macOS/App/LegalLinks.swift" "$root/macOS/App/Support.swift" "$root/macOS/App/DriveAppearance.swift" "$root/macOS/App/DriveAppearanceView.swift" \
  "$root/macOS/Tests/UISnapshots.swift" \
  "$products/StreamDriveCore.o" -lsqlite3 -o "$root/.build/uiux/ui-snapshots"
"$root/.build/uiux/ui-snapshots" "$out"
