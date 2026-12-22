from pathlib import Path
import re
import sys
# Every UI test file except the suites that need a live emulator or a physical device, and the App Store
# screenshot suite (run by .github/workflows/appstore-screenshots.yml).
excluded = {'AuthGateEmulatorUITests.swift', 'AuthGatePhysicalDeviceUITests.swift', 'AppStoreScreenshotUITests.swift'}
# `--smoke` (pull requests): whole fast suites plus the core flows below, about a third of the run.
# Pushes to main and manual runs keep every test, so a regression elsewhere still shows before release.
SMOKE_SUITES = {'EnglishSmokeUITests', 'ReadabilityRegressionUITests'}
SMOKE_TESTS = {
    'AuthGateUITests/testMembershipRequiredForAppEntry',
    'AuthGateUITests/testAuthenticatedShellHasFiveTabs',
    'AuthGateUITests/testAllPrimaryAndProfileRoutesOpen',
    'AuthGateUITests/testCreateFlowOpensAndCloses',
    'AuthGateUITests/testPostDetailPublicProfileAndEditorPreview',
    'AuthGateUITests/testUserFlowCreateARPostAndViewIt',
    'AuthGateUITests/testMapTabLoadsNearbyPosts',
    'AuthGateUITests/testStoreRequiredSafetyControlsAreReachable',
    'AuthGateUITests/testAuthGateArabicLocalizationAndRTL',
    'AuthGateUITests/testAuthGatePassesAutomatedAccessibilityAudit',
    'AuthGateUITests/testGoogleSignInButtonFollowsAppleAndNeedsConsent',
}
smoke = '--smoke' in sys.argv[1:]
selected = []
for path in sorted(Path('LociARUITests').glob('*.swift')):
    if path.name in excluded:
        continue
    source = path.read_text()
    suite = re.search(r'(?:final class|extension) (\w+UITests)\b', source)
    if not suite:
        continue
    for test in re.findall(r'func (test\w+)\(', source):
        selected.append(f'{suite.group(1)}/{test}')
if smoke:
    missing = SMOKE_TESTS - set(selected)
    if missing:
        sys.exit(f'Smoke UI tests not found (renamed or removed?): {", ".join(sorted(missing))}')
    selected = [name for name in selected if name in SMOKE_TESTS or name.split('/')[0] in SMOKE_SUITES]
for name in selected:
    print(name)
