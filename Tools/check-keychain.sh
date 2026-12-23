#!/bin/sh
set -eu
cd "$(dirname "$0")/../Packages/SignalCore"
swift build --product KeychainLifecycle
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
app="$tmp/KeychainLifecycle.app"
mkdir -p "$app/Contents/MacOS"
products=$(swift build --show-bin-path)
cp "$products/KeychainLifecycle" "$app/Contents/MacOS/"
mkdir -p "$app/Contents/Frameworks"
cp -R "$products/SQLCipher.framework" "$app/Contents/Frameworks/"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$app/Contents/MacOS/KeychainLifecycle"
codesign --force --sign - "$app/Contents/Frameworks/SQLCipher.framework"
plutil -create xml1 "$app/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string org.serein.qa.KeychainLifecycle "$app/Contents/Info.plist"
plutil -insert CFBundleExecutable -string KeychainLifecycle "$app/Contents/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
oracle=${SEREIN_SYSTEM_ORACLE:-../../Verification/System/.lake/build/bin/oracle}
echo "keychain 0" | "$oracle" production > "$tmp/expected"
"$app/Contents/MacOS/KeychainLifecycle" > "$tmp/result"
test -s "$tmp/expected"
diff -u "$tmp/expected" "$tmp/result"
echo "Signed Keychain lifecycle passed"
