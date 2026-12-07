#!/bin/bash
# A development build of Shhhcribble that can use iCloud, for trying sync
# between this Mac and the iPhone. Signed with the Apple Development
# certificate of team L9T3PX7HVH; Xcode registers what it needs for iCloud on
# the account (-allowProvisioningUpdates). It syncs against the Development
# CloudKit environment, the same one the iPhone's development build uses.
#
# It is signed differently from the installed app, so macOS asks again for the
# microphone and Accessibility. Quit the installed Shhhcribble before opening
# this one: the two would fight over the hotkey.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-$HOME/Desktop/Shhhcribble Sync Test}"
xcodebuild -scheme Shhhcribble -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath "/tmp/shhhcribble-sync-test" \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  DEVELOPMENT_TEAM=L9T3PX7HVH CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" \
  CODE_SIGN_ENTITLEMENTS="$PWD/Distribution/Shhhcribble-dev-icloud.entitlements" \
  build
mkdir -p "$OUT"
rm -rf "$OUT/Shhhcribble.app"
cp -R "/tmp/shhhcribble-sync-test/Build/Products/Debug/Shhhcribble.app" "$OUT/"
echo "Built: $OUT/Shhhcribble.app"
