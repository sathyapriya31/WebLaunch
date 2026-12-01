#!/bin/sh
# REACH Depot — runs in Xcode Cloud after each xcodebuild action (here: Archive - iOS).
#
# Install: same folder as ci_post_clone.sh (`ci_scripts/` next to the .xcodeproj), executable.
# Uses the same workflow environment variables: DEPOT_URL, DEPOT_CI_TOKEN (Secret).
#
# What it does, by the export method chosen in Depot:
#   Ad Hoc            → uploads the signed IPA to Depot, so the releases page can install it
#                       over the air on registered devices.
#   TestFlight /
#   App Store Connect → writes the release notes to TestFlight/WhatToTest.en-US.txt, which
#                       Xcode Cloud attaches to the build as TestFlight's "What to Test".
# Builds started outside Depot skip all of this.

set -eu

log() { echo "[depot] $*"; }

# Only after a successful archive: the signed exports exist only then.
if [ "${CI_XCODEBUILD_ACTION:-}" != "archive" ]; then
  log "Action is '${CI_XCODEBUILD_ACTION:-}', not archive. Nothing to do."
  exit 0
fi
if [ "${CI_XCODEBUILD_EXIT_CODE:-0}" != "0" ]; then
  log "Archive failed (exit ${CI_XCODEBUILD_EXIT_CODE}). Nothing to upload."
  exit 0
fi
if [ -z "${DEPOT_URL:-}" ] || [ -z "${DEPOT_CI_TOKEN:-}" ] || [ -z "${CI_BUILD_ID:-}" ]; then
  log "DEPOT_URL / DEPOT_CI_TOKEN / CI_BUILD_ID not set. Skipping Depot steps."
  exit 0
fi

ENDPOINT="${DEPOT_URL%/}/api/ci/builds/$CI_BUILD_ID"
AUTH="Authorization: Bearer $DEPOT_CI_TOKEN"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# --- Which export method did Depot ask for? ---------------------------------------------
STATUS=$(curl -sS --max-time 20 --retry 2 -o "$TMP/settings" -w "%{http_code}" -H "$AUTH" "$ENDPOINT" || echo "000")
case "$STATUS" in
  200) ;;
  404) log "Run $CI_BUILD_ID wasn't started from Depot. Skipping Depot steps."; exit 0 ;;
  401) log "Depot rejected DEPOT_CI_TOKEN."; exit 1 ;;
  *)   log "Couldn't reach Depot at $DEPOT_URL (HTTP $STATUS)."; exit 1 ;;
esac
METHOD=$(grep -m 1 "^export_method=" "$TMP/settings" | cut -d= -f2-)
log "Export method: $METHOD"

# --- TestFlight / App Store Connect: "What to Test" -------------------------------------
write_what_to_test() {
  # Xcode Cloud reads TestFlight/ next to the ci_scripts folder.
  dir="$(cd "$(dirname "$0")/.." && pwd)/TestFlight"
  curl -sS --max-time 20 --retry 2 -f -H "$AUTH" -o "$TMP/notes" "$ENDPOINT/notes" || {
    log "Couldn't fetch release notes; the build continues without What to Test."
    return 0
  }
  if [ ! -s "$TMP/notes" ]; then
    log "No release notes in Depot; leaving What to Test empty."
    return 0
  fi
  mkdir -p "$dir"
  cp "$TMP/notes" "$dir/WhatToTest.en-US.txt"
  log "Wrote What to Test ($(wc -c < "$dir/WhatToTest.en-US.txt" | tr -d ' ') characters)"
}

# --- Ad Hoc: upload the IPA -------------------------------------------------------------
find_ipa() {
  # The signed-app variable points at the export folder (or, defensively, the .ipa itself).
  for p in "${CI_AD_HOC_SIGNED_APP_PATH:-}" "${CI_DEVELOPMENT_SIGNED_APP_PATH:-}"; do
    [ -z "$p" ] && continue
    case "$p" in *.ipa) [ -f "$p" ] && { echo "$p"; return; } ;; esac
    [ -d "$p" ] && { f=$(find "$p" -maxdepth 2 -name "*.ipa" | head -n 1); [ -n "$f" ] && { echo "$f"; return; }; }
  done
}

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

upload_ipa() {
  IPA=$(find_ipa)
  if [ -z "$IPA" ]; then
    log "No signed IPA found (CI_AD_HOC_SIGNED_APP_PATH='${CI_AD_HOC_SIGNED_APP_PATH:-}')."
    log "Check that the workflow's Archive action uses Distribution Preparation 'Ad Hoc'."
    exit 1
  fi
  SIZE=$(stat -f%z "$IPA")
  log "IPA: $IPA ($((SIZE / 1024 / 1024)) MB)"

  # Read what the manifest needs from the app's Info.plist inside the IPA.
  unzip -p "$IPA" 'Payload/*.app/Info.plist' > "$TMP/Info.plist"
  plist() { plutil -extract "$1" raw -o - "$TMP/Info.plist" 2>/dev/null || true; }
  BUNDLE_ID=$(plist CFBundleIdentifier)
  VERSION=$(plist CFBundleShortVersionString)
  BUILD_NUMBER=$(plist CFBundleVersion)
  TITLE=$(plist CFBundleDisplayName); [ -z "$TITLE" ] && TITLE=$(plist CFBundleName)
  log "Bundle $BUNDLE_ID · version $VERSION ($BUILD_NUMBER) · \"$TITLE\""

  # 1. Ask Depot for a one-time upload URL.
  STATUS=$(curl -sS --max-time 30 --retry 2 -o "$TMP/upload" -w "%{http_code}" -X POST -H "$AUTH" "$ENDPOINT/artifact" || echo "000")
  if [ "$STATUS" != "200" ]; then
    log "Depot couldn't create an upload URL (HTTP $STATUS): $(head -c 300 "$TMP/upload" 2>/dev/null)"; exit 1
  fi
  UPLOAD_URL=$(grep -m 1 "^upload_url=" "$TMP/upload" | cut -d= -f2-)
  STORAGE_PATH=$(grep -m 1 "^path=" "$TMP/upload" | cut -d= -f2-)

  # 2. Upload straight to Supabase Storage (not through Depot).
  log "Uploading…"
  STATUS=$(curl -sS --max-time 900 --retry 2 -o "$TMP/put" -w "%{http_code}" -X PUT \
    -H "Content-Type: application/octet-stream" -H "x-upsert: true" \
    --data-binary @"$IPA" "$UPLOAD_URL" || echo "000")
  if [ "$STATUS" != "200" ]; then
    log "Upload failed (HTTP $STATUS): $(head -c 300 "$TMP/put" 2>/dev/null)"
    [ "$STATUS" = "413" ] && log "The IPA is larger than the Supabase Storage upload limit (Storage → Settings)."
    exit 1
  fi

  # 3. Tell Depot it's there.
  printf '{"path":"%s","bundle_id":"%s","version":"%s","build_number":"%s","title":"%s","size":%s}' \
    "$(json_escape "$STORAGE_PATH")" "$(json_escape "$BUNDLE_ID")" "$(json_escape "$VERSION")" \
    "$(json_escape "$BUILD_NUMBER")" "$(json_escape "$TITLE")" "$SIZE" > "$TMP/done.json"
  STATUS=$(curl -sS --max-time 30 --retry 2 -o "$TMP/patch" -w "%{http_code}" -X PATCH -H "$AUTH" \
    -H "Content-Type: application/json" --data-binary @"$TMP/done.json" "$ENDPOINT/artifact" || echo "000")
  if [ "$STATUS" != "200" ]; then
    log "Uploaded, but Depot couldn't record it (HTTP $STATUS): $(head -c 300 "$TMP/patch" 2>/dev/null)"; exit 1
  fi
  log "Uploaded. The Install button is on Depot's releases page once the build finishes."
}

case "$METHOD" in
  ad_hoc | development) upload_ipa ;;
  testflight | app_store) write_what_to_test ;;
  *) log "Unknown export method '$METHOD'. Nothing to do." ;;
esac
