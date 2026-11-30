#!/bin/bash
# Checks the packaged IPA: bundle identity, build source, signatures, the entitlements AltStore and
# StikDebug rely on, and that the Skylander fix is actually compiled into the binaries.
# Usage: verify-ipa.sh <ipa> <expected-bundle-id> <report-file>
set -uo pipefail

IPA="$1"
EXPECTED_BUNDLE_ID="$2"
REPORT="$3"

WORK=$(mktemp -d)
unzip -q "$IPA" -d "$WORK"
APP="$WORK/Payload/DolphiniOS.app"
failures=0

check() {
  local description="$1"
  shift
  if "$@"; then
    echo "PASS  $description" | tee -a "$REPORT"
  else
    echo "FAIL  $description" | tee -a "$REPORT"
    echo "::error::IPA check failed: $description"
    failures=$((failures + 1))
  fi
}

plist_value() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }
# plutil treats "." in a key as a path separator, so entitlement keys like
# com.apple.developer.kernel.increased-memory-limit need PlistBuddy (":"-separated paths).
entitlement_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null; }
has_string() { LC_ALL=C grep -a -q -F "$2" "$1"; }

: > "$REPORT"
{
  echo "IPA: $(basename "$IPA")"
  echo "IPA SHA-256: $(shasum -a 256 "$IPA" | cut -d' ' -f1)"
  echo "Size: $(stat -f %z "$IPA") bytes"
  echo
} >> "$REPORT"

check "Payload/DolphiniOS.app exists" test -d "$APP"

bundle_id=$(plist_value "$APP/Info.plist" CFBundleIdentifier)
echo "CFBundleIdentifier: $bundle_id" >> "$REPORT"
echo "CFBundleDisplayName: $(plist_value "$APP/Info.plist" CFBundleDisplayName)" >> "$REPORT"
echo "CFBundleShortVersionString: $(plist_value "$APP/Info.plist" CFBundleShortVersionString)" >> "$REPORT"
echo "DOLBuildSource: $(plist_value "$APP/Info.plist" DOLBuildSource)" >> "$REPORT"
check "Bundle ID is the unique test ID ($EXPECTED_BUNDLE_ID)" test "$bundle_id" = "$EXPECTED_BUNDLE_ID"
check "Bundle ID is not an official DolphiniOS ID" bash -c "[[ '$bundle_id' != me.oatmealdome.* ]]"
check "Build source is 'unofficial' (Firebase stays off)" test "$(plist_value "$APP/Info.plist" DOLBuildSource)" = "unofficial"

# Entitlements embedded in the main executable's signature (AltStore reads these when re-signing).
codesign -d --entitlements - --xml "$APP" > "$WORK/entitlements.plist" 2>/dev/null ||
  codesign -d --entitlements :- "$APP" > "$WORK/entitlements.plist" 2>/dev/null
{
  echo
  echo "Embedded entitlements:"
  plutil -p "$WORK/entitlements.plist" 2>&1
  echo
} >> "$REPORT"
check "get-task-allow = true (required for StikDebug to attach and enable JIT)" \
  test "$(entitlement_value "$WORK/entitlements.plist" get-task-allow)" = "true"
check "increased-memory-limit = true" \
  test "$(entitlement_value "$WORK/entitlements.plist" com.apple.developer.kernel.increased-memory-limit)" = "true"

{
  echo "Main executable signature:"
  codesign -dvv "$APP" 2>&1 | grep -E "^(Identifier|Format|Signature|TeamIdentifier|CodeDirectory)"
  echo
} >> "$REPORT"
check "App signature verifies (ad-hoc, deep, strict)" codesign --verify --deep --strict "$APP"
for item in "$APP/Frameworks/"*; do
  check "Signed: Frameworks/$(basename "$item")" codesign --verify "$item"
done
check "No embedded provisioning profile (AltStore supplies its own)" test ! -e "$APP/embedded.mobileprovision"

# The fix must be in the built binaries, not just in the source tree.
check "App binary contains the new picker (presentSkylanderPicker)" has_string "$APP/DolphiniOS" "presentSkylanderPicker"
check "App binary contains the async loader (finishLoadingSkylander:url:scoped:fileName:)" \
  has_string "$APP/DolphiniOS" "finishLoadingSkylander:url:scoped:fileName:"
check "App binary contains the save-failure alert" has_string "$APP/DolphiniOS" "Skylander Progress Not Saved"
check "libdolphin contains the new loader (SkylanderFileLoader status text)" \
  has_string "$APP/Frameworks/libdolphin.dylib" "The Skylander file is too small to be a figure dump"
check "libdolphin contains the checked flush" \
  has_string "$APP/Frameworks/libdolphin.dylib" "Failed to flush Skylander figure data"
check "libdolphin contains the on-screen save warning" \
  has_string "$APP/Frameworks/libdolphin.dylib" "could not be saved to its file"

echo >> "$REPORT"
echo "Failures: $failures" >> "$REPORT"
rm -rf "$WORK"
exit $((failures > 0))
