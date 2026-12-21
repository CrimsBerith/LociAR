import XCTest

/// App Store screenshots (scripts/appstore-screenshots). Not part of CI's UI suites (`scripts/list-ui-tests.py`):
/// run by `.github/workflows/appstore-screenshots.yml` on an iPhone 6.9" simulator, once per language.
/// The language comes from the runner environment (`TEST_RUNNER_LOCIAR_SHOT_LANG=tr` → `LOCIAR_SHOT_LANG`).
/// Every screen is captured as an attachment named `shot-…`; nothing is published and no backend is used.
@MainActor
final class AppStoreScreenshotUITests: XCTestCase {
    private var language: String {
        let value = ProcessInfo.processInfo.environment["LOCIAR_SHOT_LANG"] ?? "en"
        return value.isEmpty ? "en" : value
    }

    private var locale: String {
        switch language {
        case "tr": "tr_TR"
        case "en": "en_US"
        default: language.replacingOccurrences(of: "-", with: "_")
        }
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = true
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        addUIInterruptionMonitor(withDescription: "Permissions") { alert in
            for button in alert.buttons.allElementsBoundByIndex where button.label.contains("Allow") || button.label.contains("İzin") {
                button.tap()
                return true
            }
            return false
        }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale", locale] + arguments
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.alerts.firstMatch.waitForExistence(timeout: 3) {
            for button in springboard.alerts.firstMatch.buttons.allElementsBoundByIndex
            where button.label.contains("Allow") || button.label.contains("İzin") {
                button.tap()
                break
            }
        }
        return app
    }

    private func showcaseApp(_ extra: [String] = []) -> XCUIApplication {
        launch(["UITEST_AUTHENTICATED", "UITEST_SAMPLE_CONTENT", "UITEST_SHOWCASE"] + extra)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "shot-\(language)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Tab order: AR, Map, Share, Discover, Profile.
    private func openTab(_ app: XCUIApplication, _ index: Int) -> Bool {
        let tabs = app.tabBars.firstMatch
        guard tabs.waitForExistence(timeout: 15) else { return false }
        let button = tabs.buttons.element(boundBy: index)
        guard button.waitForExistence(timeout: 5) else { return false }
        button.tap()
        return true
    }

    /// `XCUIElement` exposes keyboard focus only through key-value coding.
    private func hasFocus(_ element: XCUIElement) -> Bool {
        element.exists && ((element.value(forKey: "hasKeyboardFocus") as? Bool) ?? false)
    }

    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.element.exists else { return }
        for candidate in [app.buttons["keyboard-done-button"], app.buttons["Done"], app.buttons["Bitti"]]
        where candidate.exists && candidate.isHittable {
            candidate.tap()
            break
        }
        if app.keyboards.element.exists {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78)))
        }
        _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
        settle(0.5)
    }

    func testShot01Map() {
        let app = showcaseApp()
        XCTAssertTrue(openTab(app, 1))
        XCTAssertTrue(app.buttons["map-new-note"].waitForExistence(timeout: 15))
        // Map tiles and 3D buildings stream in over the network.
        settle(10)
        shot(app, "01-map")
        let toggle = app.buttons["map-nearby-panel-toggle"]
        if toggle.waitForExistence(timeout: 5) {
            let handle = toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            handle.press(forDuration: 0.05, thenDragTo: handle.withOffset(CGVector(dx: 0, dy: -90)))
            settle(2)
            shot(app, "01b-map-nearby")
        }
    }

    func testShot02Discover() {
        let app = showcaseApp()
        XCTAssertTrue(openTab(app, 3))
        settle(4)
        shot(app, "02-discover")
    }

    func testShot03NoteDetail() {
        let app = showcaseApp(["UITEST_OTHER_USER", "UITEST_OPEN_POST_DIRECTLY"])
        XCTAssertTrue(app.buttons["post-like-button"].waitForExistence(timeout: 15))
        settle(3)
        shot(app, "03-note")
        app.swipeUp()
        settle(1.5)
        shot(app, "03b-note-comments")
        let profile = app.buttons["post-open-profile"]
        for _ in 0..<4 where !(profile.exists && profile.isHittable) { app.swipeUp() }
        if profile.exists && profile.isHittable {
            profile.tap()
            settle(3)
            shot(app, "03c-public-profile")
            app.navigationBars.buttons.element(boundBy: 0).tap()
            settle(1)
        }
        for _ in 0..<4 { app.swipeDown() }
        let openAR = app.buttons["post-open-ar"]
        if openAR.waitForExistence(timeout: 5), openAR.isHittable {
            openAR.tap()
            settle(6)
            shot(app, "03d-ar-viewer")
        }
    }

    func testShot04LocationNote() {
        let app = showcaseApp()
        XCTAssertTrue(openTab(app, 1))
        let opener = app.buttons["map-new-note"]
        XCTAssertTrue(opener.waitForExistence(timeout: 15))
        settle(4)
        opener.tap()
        settle(1)
        shot(app, "04a-note-choices")
        let entry = app.buttons["map-location-note"]
        guard entry.waitForExistence(timeout: 5) else { return XCTFail("location note entry missing") }
        entry.tap()
        let field = app.descendants(matching: .any)["place-note-text"]
        guard field.waitForExistence(timeout: 10) else { return XCTFail("place note field missing") }
        // Let the position estimate settle so the map centres on the note.
        settle(8)
        // The live position can re-layout the form while it settles; tap until the field takes focus.
        for _ in 0..<4 where !hasFocus(field) {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            settle(1)
        }
        guard hasFocus(field) else { return XCTFail("place note field did not take focus") }
        field.typeText(language == "tr"
            ? "Köşedeki çeşmenin suyu hâlâ buz gibi. Mutlaka bir yudum al."
            : "The fountain on this corner still runs ice cold. Take a sip.")
        dismissKeyboard(app)
        settle(1)
        shot(app, "04-location-note")
        app.swipeUp()
        settle(1)
        shot(app, "04b-location-note-identity")
    }

    func testShot05Editor() {
        let app = showcaseApp(["UITEST_EDITOR_PREVIEW", "UITEST_OPEN_EDITOR_DIRECTLY"])
        settle(6)
        let caption = app.textFields["create-caption"].exists ? app.textFields["create-caption"] : app.textViews["create-caption"]
        if caption.waitForExistence(timeout: 5) {
            caption.tap()
            caption.typeText(language == "tr"
                ? "Bu duvarın arkasındaki avluyu kimse bilmiyor. Kapıyı it!"
                : "Nobody knows about the courtyard behind this wall. Push the door!")
            dismissKeyboard(app)
        }
        settle(1)
        shot(app, "05-editor")
        let gif = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", "GIF ekle", "Add GIF")).firstMatch
        for _ in 0..<4 where !(gif.exists && gif.isHittable) { app.swipeUp() }
        guard gif.exists, gif.isHittable else { return }
        gif.tap()
        settle(3)
        shot(app, "05b-gif-picker")
        let result = app.buttons["gif-result"].firstMatch
        if result.waitForExistence(timeout: 8) {
            result.tap()
            settle(3)
            shot(app, "05c-gif-selected")
        }
    }

    func testShot06SignIn() {
        let app = launch(["UITEST_SIGNED_OUT"])
        XCTAssertTrue(app.textFields["auth-email-field"].waitForExistence(timeout: 15))
        settle(2)
        shot(app, "06a-sign-in-unchecked")
        // The sign-in buttons are dimmed until the terms box is ticked.
        let consent = app.descendants(matching: .any)["auth-terms-consent"]
        if consent.exists {
            consent.tap()
            settle(1)
            // The box sits at the leading edge of a two-line label; tap it directly if the first tap missed.
            if !consent.isSelected {
                consent.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.5)).tap()
                settle(1)
            }
        }
        shot(app, "06-sign-in")
    }

    func testShot07Onboarding() {
        let app = launch(["-hasCompletedOnboarding", "NO"])
        let next = app.buttons["onboarding-next"]
        guard next.waitForExistence(timeout: 15) else { return XCTFail("onboarding missing") }
        settle(2)
        for step in 1...4 {
            shot(app, "07-onboarding-\(step)")
            guard next.exists else { break }
            next.tap()
            settle(1.5)
        }
    }

    func testShot08ProfileAndAR() {
        let app = showcaseApp()
        if openTab(app, 4) {
            settle(3)
            shot(app, "08-profile")
        }
        if openTab(app, 0) {
            settle(6)
            shot(app, "08b-ar")
        }
        if openTab(app, 2) {
            settle(6)
            shot(app, "08c-share")
        }
    }
}
