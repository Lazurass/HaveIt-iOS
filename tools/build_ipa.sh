#!/bin/bash
# HaveIt unsigned IPA build. All build logic lives here so the GitHub
# workflow file never needs editing again.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== Engine self-test =="
python3 tools/selftest/make_test_archives.py /tmp/haveit-test
swiftc -O \
  ios/HaveIt/Engine.swift \
  ios/HaveIt/ZipEngine.swift \
  ios/HaveIt/TarGzipIso.swift \
  ios/HaveIt/StorageSaver.swift \
  tools/selftest/Stubs.swift \
  tools/selftest/main.swift \
  -o /tmp/haveit-selftest
/tmp/haveit-selftest /tmp/haveit-test

echo "== Decode app icon =="
python3 - <<'PY'
import base64, pathlib
data = base64.b64decode(pathlib.Path("assets/logo.png.b64").read_bytes())
for target in [
    "ios/HaveIt/Assets.xcassets/AppIcon.appiconset/icon-1024.png",
    "ios/HaveIt/Assets.xcassets/Logo.imageset/logo.png",
]:
    pathlib.Path(target).write_bytes(data)
print("icon decoded", len(data), "bytes")
PY

echo "== Generate project =="
brew list xcodegen >/dev/null 2>&1 || brew install xcodegen
cd ios
xcodegen generate

echo "== Build (unsigned) =="
xcodebuild \
  -project HaveIt.xcodeproj \
  -scheme HaveIt \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  build

echo "== Package IPA =="
APP=$(find DerivedData -name "HaveIt.app" -type d | head -1)
test -n "$APP"
rm -rf Payload HaveIt-unsigned.ipa
mkdir -p Payload
cp -R "$APP" Payload/
zip -qry HaveIt-unsigned.ipa Payload
ls -lh HaveIt-unsigned.ipa
