#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodebuild >/dev/null || { echo 'Xcode on macOS is required.' >&2; exit 2; }
output_dir="${LOCIAR_IOS_CI_OUTPUT:-build/ci-ios}"
mkdir -p "$output_dir"
xcodebuild -version > "$output_dir/xcode-version.txt"
xcodebuild -resolvePackageDependencies -project LociAR.xcodeproj -scheme LociAR \
  -clonedSourcePackagesDirPath "$output_dir/SourcePackages" \
  -onlyUsePackageVersionsFromResolvedFile 2>&1 | tee "$output_dir/packages.log"
# Pick an iPhone simulator that this Xcode can actually run. `simctl` lists every installed
# runtime, including ones the selected Xcode cannot use; on 10 Dec 2026 the newest one it
# offered was rejected by Xcode 26.6 ("Unable to find a device matching the provided
# destination specifier", exit 70). `xcodebuild -showdestinations` lists only eligible devices.
pick_simulator() {
  xcodebuild -project LociAR.xcodeproj -scheme LociAR -showdestinations \
    -clonedSourcePackagesDirPath "$output_dir/SourcePackages" -disableAutomaticPackageResolution \
    > "$output_dir/destinations.txt" 2>&1 || true
  python3 - "$output_dir/destinations.txt" <<'PY'
import re, sys
best = None
for line in open(sys.argv[1], encoding='utf-8', errors='replace'):
    if 'platform:iOS Simulator' not in line or 'placeholder' in line:
        continue
    fields = {key: value.strip() for key, value in re.findall(r'(\w+):([^,}]+)', line)}
    if not fields.get('name', '').startswith('iPhone') or not fields.get('id'):
        continue
    version = tuple(int(part) for part in re.findall(r'\d+', fields.get('OS', '0')))
    if best is None or version > best[0]:
        best = (version, fields['id'])
if best is None:
    sys.exit(1)
print(best[1])
PY
}
xcrun simctl list devices available -j > "$output_dir/simulators.json"
if ! simulator_id="$(pick_simulator)"; then
  # The image has no runtime this Xcode accepts: install the matching one, then pick again.
  echo 'No eligible iPhone simulator; downloading the iOS platform for this Xcode.' >&2
  xcodebuild -downloadPlatform iOS 2>&1 | tail -5
  simulator_id="$(pick_simulator)" || { echo 'No available iPhone simulator found' >&2; cat "$output_dir/destinations.txt" >&2; exit 2; }
fi
printf '%s\n' "$simulator_id" > "$output_dir/simulator-id.txt"
xcrun simctl bootstatus "$simulator_id" -b > "$output_dir/simulator-boot.log" 2>&1
xcodebuild -project LociAR.xcodeproj -scheme LociAR \
  -configuration Debug -destination "platform=iOS Simulator,id=$simulator_id" \
  -derivedDataPath "$output_dir/DerivedData" -clonedSourcePackagesDirPath "$output_dir/SourcePackages" \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -resultBundlePath "$output_dir/native-tests.xcresult" -only-testing:LociARTests -parallel-testing-enabled NO \
  -testLanguage tr -testRegion TR CODE_SIGNING_ALLOWED=NO test 2>&1 | tee "$output_dir/native-tests.log"
# Every string the Swift compiler extracted must be in the generated catalog (scripts/l10n).
python3 scripts/l10n/check_stringsdata.py "$output_dir/DerivedData"
# Release the unit-test host before Xcode attaches the UI runner to the same app.
xcrun simctl terminate "$simulator_id" com.khankartal.lociar >/dev/null 2>&1 || true
# Text-validation UI tests need a granted foreground location permission. Denial
# behavior is covered separately by UITEST_LOCATION_DENIED and the real SDK suite.
xcrun simctl privacy "$simulator_id" grant location com.khankartal.lociar
# Every simulator-safe UI test runs on main; pull requests run the smoke set (LOCIAR_IOS_UI_SCOPE=smoke).
# Physical/live/emulator suites are separate.
ui_scope=()
[[ "${LOCIAR_IOS_UI_SCOPE:-full}" == smoke ]] && ui_scope=(--smoke)
ui_list="$(python3 scripts/list-ui-tests.py ${ui_scope[@]+"${ui_scope[@]}"})"
ui_tests=()
while IFS= read -r target; do
  [[ -n "$target" ]] && ui_tests+=("-only-testing:LociARUITests/$target")
done <<< "$ui_list"
if [[ "${#ui_tests[@]}" -eq 0 ]]; then
  echo 'No simulator UI tests selected.' >&2
  exit 2
fi
xcodebuild -project LociAR.xcodeproj -scheme LociAR \
  -configuration Debug -destination "platform=iOS Simulator,id=$simulator_id" \
  -derivedDataPath "$output_dir/DerivedData" -clonedSourcePackagesDirPath "$output_dir/SourcePackages" \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -resultBundlePath "$output_dir/simulator-ui.xcresult" \
  -parallel-testing-enabled NO "${ui_tests[@]}" \
  CODE_SIGNING_ALLOWED=NO test 2>&1 | tee "$output_dir/simulator-ui.log"
