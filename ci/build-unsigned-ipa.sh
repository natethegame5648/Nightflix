#!/usr/bin/env bash
set -euo pipefail

app_version="${APP_VERSION:-}"
if [[ -z "$app_version" ]]; then
  app_version="$(
    awk -F= '
      /MARKETING_VERSION[[:space:]]*=/ {
        value=$2
        gsub(/[[:space:];]/, "", value)
        if (value != "") {
          print value
          exit
        }
      }
    ' NightFlix.xcodeproj/project.pbxproj
  )"
fi

if [[ ! "$app_version" =~ ^[0-9]+[.][0-9]+([.][0-9]+)?$ ]]; then
  echo "Invalid app version: $app_version" >&2
  exit 1
fi

runner_temp="${RUNNER_TEMP:?RUNNER_TEMP is required}"
archive_path="$runner_temp/NightFlix.xcarchive"
app_path="$archive_path/Products/Applications/NightFlix.app"
ipa_path="$runner_temp/Nightflix-v${app_version}-unsigned.ipa"
payload_path="$runner_temp/ipa/Payload"

xcodebuild \
  -project NightFlix.xcodeproj \
  -scheme NightFlix \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$archive_path" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  MARKETING_VERSION="$app_version" \
  archive

if [[ ! -d "$app_path" ]]; then
  echo "Xcode archive did not contain $app_path" >&2
  exit 1
fi

mkdir -p "$payload_path"
ditto "$app_path" "$payload_path/NightFlix.app"
cd "$runner_temp/ipa"
ditto -c -k --sequesterRsrc --keepParent Payload "$ipa_path"

if [[ ! -s "$ipa_path" ]]; then
  echo "Failed to create a valid IPA package at $ipa_path" >&2
  exit 1
fi

if ! unzip -Z1 "$ipa_path" | grep '^Payload/NightFlix.app/Info.plist$' > /dev/null; then
  echo "Failed to create a valid IPA package at $ipa_path" >&2
  exit 1
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "ipa_path=$ipa_path" >> "$GITHUB_OUTPUT"
fi

echo "Created unsigned IPA: $ipa_path"
