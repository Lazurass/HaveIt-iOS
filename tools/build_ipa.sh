#!/bin/bash
# HaveIt unsigned IPA build. All build logic lives here so the GitHub
# workflow file never needs editing again.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== Engine self-test =="
python3 tools/selftest/make_test_archives.py /tmp/haveit-test
# Hand list checked against the tree: every pure-Swift engine file the
# self-test needs, plus stubs for the SPM-backed RAR/7z engines.
SELFTEST_SOURCES=(
  ios/HaveIt/Log.swift
  ios/HaveIt/Engine.swift
  ios/HaveIt/ZipEngine.swift
  ios/HaveIt/TarGzipIso.swift
  ios/HaveIt/StorageSaver.swift
  tools/selftest/Stubs.swift
  tools/selftest/main.swift
)
for f in "${SELFTEST_SOURCES[@]}"; do test -f "$f"; done
swiftc -O "${SELFTEST_SOURCES[@]}" -o /tmp/haveit-selftest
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
# Tee the log and re-emit compiler errors as GitHub annotations so the
# exact failure is visible on the public run page without sign-in.
set +e
xcodebuild \
  -project HaveIt.xcodeproj \
  -scheme HaveIt \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath DerivedData \
  -destination "generic/platform=iOS" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  build 2>&1 | tee /tmp/haveit-build.log | tail -50
BUILD_STATUS=${PIPESTATUS[0]}
set -e
if [ "$BUILD_STATUS" -ne 0 ]; then
  grep -E "error:|BUILD FAILED|The following build commands failed" \
    /tmp/haveit-build.log | head -30 | while IFS= read -r line; do
      echo "::error::$line"
    done
  exit "$BUILD_STATUS"
fi

echo "== Package IPA =="
APP=$(find DerivedData -name "HaveIt.app" -type d | head -1)
test -n "$APP"
rm -rf Payload HaveIt-unsigned.ipa
mkdir -p Payload
cp -R "$APP" Payload/
zip -qry HaveIt-unsigned.ipa Payload
ls -lh HaveIt-unsigned.ipa
