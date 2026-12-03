#!/usr/bin/env bash
# Builds a notarized Developer ID copy of iMCP for the fork's own Macs.
set -euo pipefail

cd "$(dirname "$0")/.."

DIST_DIR="${DIST_DIR:-dist}"
ARCHIVE_PATH="${DIST_DIR}/iMCP.xcarchive"
EXPORT_DIR="${DIST_DIR}/export"
APP_BUNDLE="${EXPORT_DIR}/iMCP.app"
APP_ZIP="${DIST_DIR}/iMCP.zip"
KEYCHAIN_PROFILE="${KEYCHAIN_PROFILE:-}"

print_usage() {
  cat <<'EOF'
Usage: Scripts/release.sh [command]

Commands:
  all       archive, export, notarize, and staple (default)
  archive   Archive the Release configuration
  export    Export the archive with Developer ID and check its signature
  notarize  Submit the exported app to the notary service and staple the ticket
  help      Show this help

Environment:
  KEYCHAIN_PROFILE  notarytool keychain profile (required for notarize),
                    created with `xcrun notarytool store-credentials`
  DIST_DIR          Output directory (default: dist)

The result is dist/iMCP.zip, which holds the stapled app.
EOF
}

# The project sets the team once; the export and the checks use the same one.
team_id() {
  xcodebuild -quiet -project iMCP.xcodeproj -target iMCP -configuration Release -showBuildSettings \
    | awk -F ' = ' '/ DEVELOPMENT_TEAM = / { print $2; exit }'
}

archive() {
  rm -rf "${ARCHIVE_PATH}"
  mkdir -p "${DIST_DIR}"
  echo "Archiving to ${ARCHIVE_PATH}"
  xcodebuild -quiet -scheme iMCP -configuration Release -destination "generic/platform=macOS" \
    -archivePath "${ARCHIVE_PATH}" -allowProvisioningUpdates archive
}

# Export re-signs the app, the nested imcp-server, and imcp with Developer ID,
# and automatic signing creates the Developer ID profile that WeatherKit needs.
export_app() {
  local team options
  team="$(team_id)"
  options="${DIST_DIR}/export-options.plist"
  cat > "${options}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>developer-id</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${team}</string>
</dict>
</plist>
EOF
  rm -rf "${EXPORT_DIR}"
  echo "Exporting Developer ID app to ${EXPORT_DIR}"
  xcodebuild -quiet -exportArchive -archivePath "${ARCHIVE_PATH}" -exportPath "${EXPORT_DIR}" \
    -exportOptionsPlist "${options}" -allowProvisioningUpdates
  check_signature "${team}"
}

check_signature() {
  local team="$1" code
  codesign --verify --deep --strict "${APP_BUNDLE}"
  for code in "${APP_BUNDLE}" "${APP_BUNDLE}/Contents/MacOS/imcp-server" "${APP_BUNDLE}/Contents/Helpers/imcp"; do
    local details
    details="$(codesign -dvv "${code}" 2>&1)"
    if ! grep -q "^Authority=Developer ID Application: .*(${team})$" <<< "${details}" \
      || ! grep -q "^TeamIdentifier=${team}$" <<< "${details}" \
      || ! grep -q "flags=.*runtime" <<< "${details}"; then
      echo "error: ${code} isn't signed with Developer ID and Hardened Runtime for team ${team}." >&2
      exit 1
    fi
  done
  echo "Signed with Developer ID for team ${team}"
}

notarize() {
  if [[ -z "${KEYCHAIN_PROFILE}" ]]; then
    echo "error: Set KEYCHAIN_PROFILE to a notarytool keychain profile." >&2
    exit 1
  fi
  local submission="${DIST_DIR}/iMCP-notarize.zip"
  ditto -c -k --keepParent "${APP_BUNDLE}" "${submission}"
  echo "Submitting to the notary service"
  xcrun notarytool submit "${submission}" --keychain-profile "${KEYCHAIN_PROFILE}" --wait
  rm -f "${submission}"
  xcrun stapler staple "${APP_BUNDLE}"
  spctl --assess --type execute --verbose=2 "${APP_BUNDLE}"
  ditto -c -k --keepParent "${APP_BUNDLE}" "${APP_ZIP}"
  echo "Done: ${APP_ZIP}"
}

case "${1:-all}" in
  all)
    archive
    export_app
    notarize
    ;;
  archive) archive ;;
  export) export_app ;;
  notarize) notarize ;;
  help | -h | --help) print_usage ;;
  *)
    print_usage >&2
    exit 1
    ;;
esac
