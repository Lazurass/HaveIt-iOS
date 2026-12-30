#!/bin/bash
# HaveIt unsigned IPA build. All build logic lives here so the GitHub
# workflow file never needs editing again.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== v0.5 assertions (picker types + version keys) =="
grep -q "havePickerTypes" ios/HaveIt/ContentView.swift
grep -q "CFBundleShortVersionString" ios/project.yml
grep -q 'MARKETING_VERSION: "0.5"' ios/project.yml
echo "== Engine self-test =="
TEST_DIR=$(mktemp -d /tmp/haveit-test.XXXXXX)
python3 tools/selftest/make_test_archives.py "$TEST_DIR"
# Hand list checked against the tree: every pure-Swift engine file the
# self-test needs, plus stubs for the SPM-backed RAR/7z engines.
# Derived from the tree: every pure-Swift engine/tool file, excluding
# SwiftUI views and the SPM-backed RAR/7z engines (stubbed).
SELFTEST_SOURCES=()
for f in ios/HaveIt/*.swift; do
  case "$(basename "$f")" in
    HaveItApp.swift|ContentView.swift|ArchiveDetailView.swift|PackView.swift|ToolsView.swift|Theme.swift|Models.swift|RarEngine.swift|SevenZipEngine.swift)
      ;;
    *)
      SELFTEST_SOURCES+=("$f")
      ;;
  esac
done
SELFTEST_SOURCES+=(tools/selftest/Stubs.swift tools/selftest/main.swift)
echo "self-test sources: ${SELFTEST_SOURCES[*]}"
for f in "${SELFTEST_SOURCES[@]}"; do test -f "$f"; done
set +e
swiftc -O "${SELFTEST_SOURCES[@]}" -o /tmp/haveit-selftest 2>&1 | tee /tmp/haveit-selftest.log
SELFTEST_STATUS=${PIPESTATUS[0]}
if [ "$SELFTEST_STATUS" -eq 0 ]; then
  /tmp/haveit-selftest "$TEST_DIR" 2>&1 | tee -a /tmp/haveit-selftest.log
  SELFTEST_STATUS=${PIPESTATUS[0]}
fi
set -e
if [ "$SELFTEST_STATUS" -ne 0 ]; then
  { grep -E "error:|FAIL:|Fatal error|precondition|assert" /tmp/haveit-selftest.log || true; } | head -30 | while IFS= read -r line; do
    echo "::error::$line"
  done
  exit "$SELFTEST_STATUS"
fi

echo "== Decode app icon =="
python3 - <<'PY'
import base64, pathlib
data = base64.b64decode(pathlib.Path("assets/logo.png.b64").read_bytes(), validate=False)
assert data[:8] == bytes([137,80,78,71,13,10,26,10]), "icon is not PNG"
for target in [
    "ios/HaveIt/Assets.xcassets/AppIcon.appiconset/icon-1024.png",
    "ios/HaveIt/Assets.xcassets/Logo.imageset/logo.png",
]:
    pathlib.Path(target).write_bytes(data)
print("icon decoded", len(data), "bytes")
PY

echo "== Generate project =="
# Prebuilt XcodeGen, pinned — never brew-build it on the Intel pool.
XCODEGEN_VERSION="2.42.0"
if ! command -v xcodegen >/dev/null 2>&1; then
  curl -fsSL -o /tmp/xcodegen.zip \
    "https://github.com/yonaskolb/XcodeGen/releases/download/${XCODEGEN_VERSION}/xcodegen.zip"
  rm -rf /tmp/xcodegen-dist
  mkdir -p /tmp/xcodegen-dist
  unzip -q /tmp/xcodegen.zip -d /tmp/xcodegen-dist
  # Keep bin+share together (PRODUCT_NAME breaks if the binary is copied alone).
  export PATH="/tmp/xcodegen-dist/xcodegen/bin:$PATH"
fi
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
  { grep -E "error:|BUILD FAILED|The following build commands failed" \
    /tmp/haveit-build.log || true; } | head -30 | while IFS= read -r line; do
      echo "::error::$line"
    done
  exit "$BUILD_STATUS"
fi

echo "== Package IPA =="
APP=$(find DerivedData -name "HaveIt.app" -type d | sort | head -1)
echo "app: $APP"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Info.plist")
echo "app version: $VERSION (build $BUILD)"
test "$VERSION" = "0.5" && test "$BUILD" = "5"
test -n "$APP"
rm -rf Payload HaveIt-unsigned.ipa
mkdir -p Payload
cp -R "$APP" Payload/
zip -qry HaveIt-unsigned.ipa Payload
ls -lh HaveIt-unsigned.ipa
