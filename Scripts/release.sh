#!/usr/bin/env bash
# Builds a notarized Developer ID copy of iMCP for the fork's own Macs.
set -euo pipefail

cd "$(dirname "$0")/.."

DIST_DIR="${DIST_DIR:-dist}"
ARCHIVE_PATH="${DIST_DIR}/iMCP.xcarchive"
EXPORT_DIR="${DIST_DIR}/export"
APP_BUNDLE="${EXPORT_DIR}/iMCP.app"
APP_ZIP="${DIST_DIR}/iMCP.zip"
UPLOAD_DIR="${DIST_DIR}/upload"

print_usage() {
  cat <<'EOF'
Usage: Scripts/release.sh [command]

Commands:
  all       archive and notarize (default)
  archive   Archive the Release configuration
  export    Export the archive with Developer ID and check its signature, without notarizing
  notarize  Upload the archive to the notary service, wait, and export the stapled app
  help      Show this help

Environment:
  DIST_DIR  Output directory (default: dist)

Notarization uses the Apple Account that Xcode is signed in to
(Xcode > Settings > Accounts), so it needs no notarytool credentials.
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

# Notarization takes a few minutes. Until it finishes, -exportNotarizedApp fails,
# so poll it for up to 30 minutes, after which the notary service has stalled
# or rejected the app.
NOTARY_POLL_SECONDS=30
NOTARY_POLL_ATTEMPTS=60

notarize() {
  local team options log attempt
  team="$(team_id)"
  options="${DIST_DIR}/upload-options.plist"
  log="${DIST_DIR}/export-notarized.log"
  cat > "${options}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>developer-id</string>
  <key>destination</key>
  <string>upload</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${team}</string>
</dict>
</plist>
EOF
  rm -rf "${UPLOAD_DIR}" "${EXPORT_DIR}"
  echo "Uploading to the notary service"
  xcodebuild -quiet -exportArchive -archivePath "${ARCHIVE_PATH}" -exportPath "${UPLOAD_DIR}" \
    -exportOptionsPlist "${options}" -allowProvisioningUpdates

  echo "Waiting for notarization"
  for ((attempt = 1; attempt <= NOTARY_POLL_ATTEMPTS; attempt++)); do
    if xcodebuild -exportNotarizedApp -archivePath "${ARCHIVE_PATH}" -exportPath "${EXPORT_DIR}" \
      > "${log}" 2>&1; then
      break
    fi
    if ((attempt == NOTARY_POLL_ATTEMPTS)); then
      echo "error: The notarized app wasn't ready after $((NOTARY_POLL_SECONDS * attempt)) seconds." >&2
      tail -20 "${log}" >&2
      exit 1
    fi
    sleep "${NOTARY_POLL_SECONDS}"
  done

  check_signature "${team}"
  xcrun stapler validate "${APP_BUNDLE}"
  spctl --assess --type execute --verbose=2 "${APP_BUNDLE}"
  rm -f "${APP_ZIP}"
  ditto -c -k --keepParent "${APP_BUNDLE}" "${APP_ZIP}"
  echo "Done: ${APP_ZIP}"
}

case "${1:-all}" in
  all)
    archive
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
