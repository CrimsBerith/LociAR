#!/bin/bash
# Captures the App Store screenshot source images on a 6.9" iPhone simulator (1320 × 2868), one run per language.
# macOS + Xcode only. Used by .github/workflows/appstore-screenshots.yml; also runs on a Mac:
#   bash scripts/appstore-screenshots/capture.sh            # tr and en
#   LOCIAR_SHOT_LANGS="tr en de" bash scripts/appstore-screenshots/capture.sh
# Output: build/appstore-shots/raw/<lang>/shot-<lang>-<name>.png. Then compose with compose.py.
# The app runs on inert UI-test fixtures (UITEST_SHOWCASE); nothing is published or uploaded.
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v xcodebuild >/dev/null || { echo 'Xcode on macOS is required.' >&2; exit 2; }
out="${LOCIAR_SHOT_OUTPUT:-build/appstore-shots}"
langs="${LOCIAR_SHOT_LANGS:-tr en}"
mkdir -p "$out/raw"
packages="$out/SourcePackages"
xcodebuild -version | tee "$out/xcode-version.txt"
xcodebuild -resolvePackageDependencies -project LociAR.xcodeproj -scheme LociAR \
  -clonedSourcePackagesDirPath "$packages" -onlyUsePackageVersionsFromResolvedFile > "$out/packages.log" 2>&1

# A 6.9" iPhone (1320 × 2868): reuse one this Xcode lists, otherwise create one on the newest iOS runtime.
xcodebuild -project LociAR.xcodeproj -scheme LociAR -showdestinations \
  -clonedSourcePackagesDirPath "$packages" -disableAutomaticPackageResolution > "$out/destinations.txt" 2>&1 || true
sim="$(python3 - "$out/destinations.txt" <<'PY'
import re, sys
best = None
for line in open(sys.argv[1], encoding='utf-8', errors='replace'):
    if 'platform:iOS Simulator' not in line or 'placeholder' in line:
        continue
    f = {k: v.strip() for k, v in re.findall(r'(\w+):([^,}]+)', line)}
    rank = {'iPhone 17 Pro Max': 3, 'iPhone 16 Pro Max': 2, 'iPhone Air': 1}.get(f.get('name', ''), 0)
    if not rank or not f.get('id'):
        continue
    key = (rank, tuple(int(p) for p in re.findall(r'\d+', f.get('OS', '0'))))
    if best is None or key > best[0]:
        best = (key, f['id'])
print(best[1] if best else '')
PY
)"
if [[ -z "$sim" ]]; then
  runtime="$(xcrun simctl list runtimes available -j | python3 -c '
import json, sys
rs = [r for r in json.load(sys.stdin)["runtimes"] if r.get("platform") == "iOS" and r.get("isAvailable")]
rs.sort(key=lambda r: [int(p) for p in r["version"].split(".")])
print(rs[-1]["identifier"] if rs else "")')"
  [[ -n "$runtime" ]] || xcodebuild -downloadPlatform iOS
  runtime="${runtime:-$(xcrun simctl list runtimes available -j | python3 -c 'import json,sys; print([r for r in json.load(sys.stdin)["runtimes"] if r.get("platform")=="iOS"][-1]["identifier"])')}"
  for type in com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max; do
    sim="$(xcrun simctl create 'LociDrop Shots' "$type" "$runtime" 2>/dev/null)" && break
  done
fi
[[ -n "$sim" ]] || { echo 'No 6.9" iPhone simulator available.' >&2; exit 2; }
echo "Simulator: $sim"
xcrun simctl bootstatus "$sim" -b > "$out/boot.log" 2>&1
xcrun simctl ui "$sim" appearance dark || true
# No spell-check underlines or suggestions in typed sample text.
for domain in -g com.apple.Preferences; do
  for key in KeyboardAutocorrection KeyboardCheckSpelling KeyboardPrediction KeyboardShowPredictionBar; do
    xcrun simctl spawn "$sim" defaults write "$domain" "$key" -bool NO || true
  done
done
xcrun simctl status_bar "$sim" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
  --cellularMode active --cellularBars 4 --operatorName '' --batteryState charged --batteryLevel 100
# Galata, Istanbul: the showcase notes sit around here. A slow route a metre wide keeps fresh fixes coming,
# so the location-note composer gets a live position (a single `location set` fix goes stale there).
galata_route() {
  python3 -c '
for i in range(120):
    d = 0.00001 if i % 2 else 0
    print(f"{41.02520 + d:.6f},{28.97420 + d:.6f}", end=" ")'
}
start_location() {
  xcrun simctl location "$sim" clear >/dev/null 2>&1 || true
  # shellcheck disable=SC2046
  xcrun simctl location "$sim" start --speed=0.1 --interval=1 $(galata_route) || \
    xcrun simctl location "$sim" set 41.02520,28.97420 || true
}

derived="$out/DerivedData"
xcodebuild -project LociAR.xcodeproj -scheme LociAR -configuration Debug \
  -destination "platform=iOS Simulator,id=$sim" -derivedDataPath "$derived" \
  -clonedSourcePackagesDirPath "$packages" -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  LOCIAR_GOOGLE_CLIENT_ID=000000000000-screenshots.apps.googleusercontent.com \
  CODE_SIGNING_ALLOWED=NO build-for-testing > "$out/build.log" 2>&1 || { tail -60 "$out/build.log"; exit 1; }

status=0
for lang in $langs; do
  xcrun simctl terminate "$sim" com.khankartal.lociar >/dev/null 2>&1 || true
  xcrun simctl privacy "$sim" grant location com.khankartal.lociar || true
  start_location
  result="$out/shots-$lang.xcresult"
  rm -rf "$result"
  TEST_RUNNER_LOCIAR_SHOT_LANG="$lang" xcodebuild -project LociAR.xcodeproj -scheme LociAR -configuration Debug \
    -destination "platform=iOS Simulator,id=$sim" -derivedDataPath "$derived" \
    -clonedSourcePackagesDirPath "$packages" -disableAutomaticPackageResolution \
    -resultBundlePath "$result" -parallel-testing-enabled NO \
    -only-testing:LociARUITests/AppStoreScreenshotUITests \
    CODE_SIGNING_ALLOWED=NO test-without-building > "$out/test-$lang.log" 2>&1 || status=1
  # Failing screens and why, in the job log.
  grep -E "error: -\[|Test Case .* failed|XCTAssert|XCTFail" "$out/test-$lang.log" | head -20 || true
  rm -rf "$out/export-$lang"
  xcrun xcresulttool export attachments --path "$result" --output-path "$out/export-$lang"
  python3 scripts/appstore-screenshots/collect.py "$out/export-$lang" "$out/raw/$lang"
done
ls -R "$out/raw"
# Sessions that cannot download workflow artifacts read the images from the job log instead:
# LOCIAR_SHOT_LOG_IMAGES=1 prints each one as a high-quality JPEG in base64 between BEGIN/END lines.
if [[ "${LOCIAR_SHOT_LOG_IMAGES:-0}" == 1 ]]; then
  for png in "$out"/raw/*/*.png; do
    jpg="${png%.png}.jpg"
    sips -s format jpeg -s formatOptions 92 "$png" --out "$jpg" >/dev/null
    echo "----BEGIN $(basename "$jpg")----"
    base64 -i "$jpg" -b 2000
    echo "----END $(basename "$jpg")----"
    rm -f "$jpg"
  done
fi
# Failed screens are listed in test-<lang>.log; the images that were captured are still kept.
exit $status
