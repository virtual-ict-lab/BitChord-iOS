import XCTest

@MainActor
final class ReplayVerificationTests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "app.bitchord.BitChord")

    private func launch(at date: String, home: Bool = false) {
        continueAfterFailure = false
        app.launchArguments = ["--verify-annual-replay", "-onboarding_done", "YES",
                               "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        if home { app.launchArguments.append("--verify-replay-home") }
        app.launchEnvironment["BITCHORD_REPLAY_TEST_DATE"] = date
        app.launch()
    }

    private func openStory() {
        launch(at: "2027-01-15T12:00:00Z")
        let card = app.buttons["annualReplayCard"]
        XCTAssertTrue(card.waitForExistence(timeout: 30))
        XCTAssertTrue(card.label.contains("2026"))
        card.tap()
        let next = app.buttons["annualReplayNext"]
        if !next.waitForExistence(timeout: 3) {
            // With VoiceOver enabled the first touch focuses the Library card.
            card.doubleTap()
        }
        XCTAssertTrue(next.waitForExistence(timeout: 10))
    }

    private func page(_ index: Int) -> XCUIElement {
        app.descendants(matching: .any)["annualReplayPage\(index)"].firstMatch
    }

    private func pauseAtCover() {
        openStory()
        app.buttons["annualReplayPause"].tap()
        for _ in 0..<4 where !page(0).exists { app.buttons["annualReplayBack"].tap() }
        XCTAssertTrue(page(0).exists)
    }

    private func capture(_ name: String) throws {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AnnualReplayEvidence", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try app.debugDescription.write(to: dir.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 1)
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: dir.appendingPathComponent(name + ".png"))
    }

    func testHomeAnnualReplay() {
        launch(at: "2027-01-15T12:00:00Z", home: true)
        let banner = app.buttons["homeAnnualReplayCard"]
        XCTAssertTrue(banner.waitForExistence(timeout: 30))
        XCTAssertTrue(banner.label.contains("2026"))
        banner.tap()
        XCTAssertTrue(app.buttons["annualReplayNext"].waitForExistence(timeout: 10))
        app.terminate()
        launch(at: "2027-02-02T12:00:00Z", home: true)
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["homeAnnualReplayCard"].exists)
    }

    func testOrdinaryReplayOutsideSeason() {
        launch(at: "2027-02-01T12:00:00Z")
        let ordinaryCard = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "regularReplayCard")).firstMatch
        XCTAssertTrue(ordinaryCard.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["annualReplayCard"].exists)
        ordinaryCard.tap()
        let close = app.buttons["ordinaryReplayStoryClose"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        close.tap()
        XCTAssertTrue(app.navigationBars["Replay"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["2027"].exists)
        XCTAssertFalse(app.buttons["annualReplayNext"].exists)
    }

    func testNavigationAndDetails() throws {
        pauseAtCover()
        try capture("small-cover")
        page(0).swipeLeft()
        XCTAssertTrue(page(1).waitForExistence(timeout: 2), "Horizontal swipe advances once")
        page(1).swipeRight()
        XCTAssertTrue(page(0).waitForExistence(timeout: 2), "Reverse swipe returns to cover")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.52)).tap()
        XCTAssertTrue(page(1).waitForExistence(timeout: 2), "Right tap")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.52)).tap()
        XCTAssertTrue(page(0).waitForExistence(timeout: 2), "Left tap")
        app.buttons["annualReplayNext"].tap()
        app.buttons["annualReplayNext"].tap()
        XCTAssertTrue(page(2).waitForExistence(timeout: 2))
        try capture("monthly-wave")
        app.buttons["annualReplayBack"].tap()
        XCTAssertTrue(page(1).exists)
        app.buttons["annualReplayDetails"].tap()
        XCTAssertTrue(app.navigationBars["Replay"].waitForExistence(timeout: 5))
        try capture("details")
    }

    func testHoldAndBackground() throws {
        pauseAtCover()
        app.buttons["annualReplayNext"].tap()
        app.buttons["annualReplayBack"].tap()
        app.buttons["annualReplayPause"].tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.43, dy: 0.52)).press(forDuration: 7)
        let heldOnCover = page(0).exists
        if !heldOnCover { try capture("after-hold") }
        XCTAssertTrue(heldOnCover, "Long press must preserve the page")
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 7)
        app.activate()
        XCTAssertTrue(page(0).exists, "Background time must not advance the page")
        XCTAssertTrue(page(1).waitForExistence(timeout: 9), "Automatic advance must resume")
    }

    private func openSummary() throws {
        pauseAtCover()
        let next = app.buttons["annualReplayNext"]
        for index in 1...22 {
            next.tap()
            XCTAssertTrue(page(index).waitForExistence(timeout: 2))
            if app.buttons["annualReplayShare"].exists { break }
            if page(index).label.contains("夜明け前") { try capture("top-track") }
        }
        app.buttons["annualReplayShare"].tap()
        let save = app.buttons["annualReplaySave"]
        XCTAssertTrue(save.waitForExistence(timeout: 15))
        try capture("share-preview")
    }

    func testSaveSummary() throws {
        try openSummary()
        let save = app.buttons["annualReplaySave"]
        // On iPhone SE the 9:16 preview initially fills the sheet.
        app.swipeUp()
        save.tap()
        // The Files extension starts out of process on a fresh simulator.
        // Wait for its own action, not the sheet underneath it.
        let confirm = app.buttons["DOCPicker.actionButton"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 60), "Files did not finish loading")
        try capture("files-picker")
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()
        let dismissed = NSPredicate(format: "exists == false")
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: dismissed, object: confirm)], timeout: 15)
        XCTAssertEqual(result, .completed)
        XCTAssertTrue(save.waitForExistence(timeout: 5))

    }

    func testShareSummary() throws {
        try openSummary()
        app.buttons["replayShareLink"].tap()
        let sheet = app.otherElements["ActivityListView"]
        let copy = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["コピー", "Copy"])).firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 4) || copy.waitForExistence(timeout: 4))
        Thread.sleep(forTimeInterval: 0.8)
        try capture("system-share")
    }

    // Invoked separately after applying each real simulator accessibility setting.
    func testAccessiblePaging() throws {
        openStory()
        XCTAssertFalse(app.buttons["annualReplayPause"].exists)
        Thread.sleep(forTimeInterval: 7)
        XCTAssertTrue(page(0).exists, "Accessibility mode should preserve the page")
        let next = app.buttons["annualReplayNext"]
        next.tap()
        if !page(1).waitForExistence(timeout: 2) { next.doubleTap() }
        XCTAssertTrue(page(1).exists)
        try capture("accessible-page")
    }
}
