#!/bin/sh
# PHASE 0 SPIKE VERSION: shows where Xcode Cloud puts the signed exports.
# Phase 2 replaces this with: upload the Ad Hoc / Development IPA to Depot,
# and write TestFlight/WhatToTest.en-US.txt for TestFlight workflows.

set -eu

echo "=== REACH Depot spike: ci_post_xcodebuild ==="
echo "CI_XCODEBUILD_ACTION=${CI_XCODEBUILD_ACTION:-<unset>}"
echo "CI_XCODEBUILD_EXIT_CODE=${CI_XCODEBUILD_EXIT_CODE:-<unset>}"
echo "CI_ARCHIVE_PATH=${CI_ARCHIVE_PATH:-<unset>}"

for var in CI_AD_HOC_SIGNED_APP_PATH CI_DEVELOPMENT_SIGNED_APP_PATH CI_APP_STORE_SIGNED_APP_PATH; do
  eval "path=\${$var:-}"
  if [ -n "$path" ]; then
    echo "$var=$path"
    ls -la "$path" || true
  else
    echo "$var=<unset>"
  fi
done
