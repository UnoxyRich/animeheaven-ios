import XCTest

final class AnimeHeavenUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLiveEpisodeOnePlaysFirstMinuteAtDoubleSpeed() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestDisableAutoScroll", "-UITestLivePlayback"]
        app.launch()

        let status = app.staticTexts["ci.live-playback"]
        XCTAssertTrue(status.waitForExistence(timeout: 120), "Live episode lookup or player launch failed: \(app.debugDescription)")
        let ended = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value CONTAINS %@", "phase=ended"), object: status
        )
        let result = XCTWaiter.wait(for: [ended], timeout: 150)
        let value = status.value as? String ?? "missing status"
        print("Live playback: \(value)")
        XCTAssertEqual(result, .completed, "The live one-minute clip did not finish: \(value)")
        XCTAssertTrue(value.contains("double=true"), "AVPlayer never played at 2×: \(value)")
        XCTAssertTrue(value.contains("frame=true"), "AVPlayer did not decode a video frame: \(value)")
        let position = value.split(separator: ";")
            .first(where: { $0.hasPrefix("position=") })
            .flatMap { Int($0.dropFirst("position=".count).replacingOccurrences(of: ",", with: "")) } ?? -1
        XCTAssertGreaterThanOrEqual(position, 58_000, "Playback ended before the first minute")
        XCTAssertLessThanOrEqual(position, 61_000, "Playback must not go beyond the first minute")
        app.terminate()
    }

    @MainActor
    func testFullAppWalkthroughCapturesScreenshots() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestDisableAutoScroll", "-UITestTrackArtwork"]
        app.launch()

        // 1. Home (Schedule) — Liquid Glass Floating Tab Bar
        let scheduleTab = app.buttons["tab.schedule"]
        XCTAssertTrue(scheduleTab.waitForExistence(timeout: 15), "Schedule tab should appear on launch")
        XCTAssertTrue(app.buttons["tab.new"].exists)
        XCTAssertTrue(app.buttons["tab.popular"].exists)
        XCTAssertTrue(app.buttons["tab.bookmarks"].exists)
        let header = app.staticTexts["topbar.title"]
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        XCTAssertEqual(header.label, "For You")
        XCTAssertGreaterThan(header.frame.width, 48, "The Home title must not collapse into an icon-only tile.")
        XCTAssertTrue(app.staticTexts["Popular Today"].waitForExistence(timeout: 15), "Home Popular Today section should load")
        waitForArtwork(in: app, screen: "home")
        attachScreenshot(named: "01-ios-home-schedule")

        // 2. New Releases tab
        app.buttons["tab.new"].tap()
        XCTAssertTrue(app.staticTexts["Latest Releases"].waitForExistence(timeout: 15))
        waitForArtwork(in: app, screen: "new")
        attachScreenshot(named: "02-ios-new")

        // 3. Popular tab
        app.buttons["tab.popular"].tap()
        XCTAssertTrue(app.staticTexts["Ranked by Views"].waitForExistence(timeout: 15))
        waitForArtwork(in: app, screen: "popular")
        attachScreenshot(named: "03-ios-popular")

        // 4. Bookmarks tab
        app.buttons["tab.bookmarks"].tap()
        sleep(1)
        attachScreenshot(named: "04-ios-bookmarks")

        // 5. Return to Schedule and open Search with full query (dismissing keyboard cleanly)
        scheduleTab.tap()
        sleep(1)
        let searchBtn = app.buttons["topbar.search"]
        XCTAssertTrue(searchBtn.waitForExistence(timeout: 10), "Search button should be visible")
        searchBtn.tap()
        XCTAssertTrue(app.navigationBars["Search"].waitForExistence(timeout: 10), "Search screen should open")
        let searchField = app.textFields["search.input"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), "Search field should exist")
        searchField.tap()
        let keyboardContinue = app.buttons["Continue"]
        if keyboardContinue.waitForExistence(timeout: 2) {
            keyboardContinue.tap()
            sleep(1)
            searchField.tap()
        }
        searchField.typeText("frieren\n")
        if app.keyboards.buttons["Search"].exists {
            app.keyboards.buttons["Search"].tap()
        }
        let frierenResult = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Frieren")).firstMatch
        _ = frierenResult.waitForExistence(timeout: 15)
        sleep(2)
        attachScreenshot(named: "05-ios-search-results")

        // Navigate back from Search
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(scheduleTab.waitForExistence(timeout: 10))

        // 6. Settings (Default Cinema Dark)
        let settingsBtn = app.buttons["topbar.settings"]
        XCTAssertTrue(settingsBtn.waitForExistence(timeout: 10), "Settings button should be visible")
        settingsBtn.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), "Settings screen should open")
        sleep(1)
        attachScreenshot(named: "06-ios-settings-dark")

        // 7. Switch Theme to Midnight Indigo
        let indigoTheme = app.buttons["theme.dark2"]
        XCTAssertTrue(indigoTheme.waitForExistence(timeout: 5), "Midnight Indigo theme button should exist")
        indigoTheme.tap()
        sleep(1)
        attachScreenshot(named: "07-ios-settings-indigo")

        // 8. Return to Home in Midnight Indigo
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(scheduleTab.waitForExistence(timeout: 10))
        waitForArtwork(in: app, screen: "home")
        attachScreenshot(named: "08-ios-home-indigo")

        // 9. Switch Theme to Classic Light and verify Settings contrast
        XCTAssertTrue(settingsBtn.waitForExistence(timeout: 10), "Settings button should be visible")
        settingsBtn.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), "Settings screen should open")
        let lightTheme = app.buttons["theme.light"]
        XCTAssertTrue(lightTheme.waitForExistence(timeout: 5), "Classic Light theme button should exist")
        if !lightTheme.isHittable {
            app.swipeUp()
        }
        lightTheme.tap()
        sleep(1)
        attachScreenshot(named: "09-ios-settings-light")

        // 10. Return to Home (Classic Light) and open Featured Anime Detail
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(scheduleTab.waitForExistence(timeout: 10))
        let heroDetails = app.buttons["hero.details"].firstMatch
        XCTAssertTrue(heroDetails.waitForExistence(timeout: 10), "Hero Details button should exist")
        heroDetails.tap()
        let myListButton = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "My List")).firstMatch
        _ = myListButton.waitForExistence(timeout: 15)
        sleep(2)
        attachScreenshot(named: "10-ios-detail")
    }

    @MainActor
    func testNavBarHitTestingDoesNotPassThroughToUnderlyingCards() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-UITestDisableAutoScroll"]
        app.launch()

        let scheduleTab = app.buttons["tab.schedule"]
        let newTab = app.buttons["tab.new"]
        let popularTab = app.buttons["tab.popular"]
        XCTAssertTrue(scheduleTab.waitForExistence(timeout: 15), "Schedule tab should appear on launch")

        // Switch to New Releases so scrollable anime cards fill the screen behind both bars.
        newTab.tap()
        XCTAssertTrue(app.staticTexts["Latest Releases"].waitForExistence(timeout: 15), "New Releases catalog should load")

        // Scroll slightly so anime rows sit directly beneath both top and bottom navigation chrome.
        let scrollStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
        let scrollEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        scrollStart.press(forDuration: 0.05, thenDragTo: scrollEnd)
        sleep(1)

        // 1. Off-center corner tap on an unselected bottom tab must switch tabs, not open a card underneath.
        popularTab.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.18)).tap()
        XCTAssertTrue(app.staticTexts["Ranked by Views"].waitForExistence(timeout: 15), "Off-center tap on Popular tab should switch to Popular")
        XCTAssertTrue(popularTab.exists && popularTab.isSelected, "Popular tab should remain visible and selected")

        scrollStart.press(forDuration: 0.05, thenDragTo: scrollEnd)
        sleep(1)

        // 2. Off-center opposite corner tap on New tab must switch back cleanly.
        newTab.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.82)).tap()
        let newSelected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: newTab)
        XCTAssertEqual(XCTWaiter.wait(for: [newSelected], timeout: 10), .completed, "Off-center tap on New tab should switch back to New")
        XCTAssertTrue(newTab.exists, "Bottom nav bar must stay visible instead of pushing an underlying anime")

        // 3. Stray taps in bottom bar chrome margins directly over anime cards must be absorbed.
        let appOrigin = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
        let topFadePoint = CGVector(
            dx: newTab.frame.midX - app.frame.minX,
            dy: newTab.frame.minY - 5 - app.frame.minY
        )
        let bottomMarginPoint = CGVector(
            dx: popularTab.frame.midX - app.frame.minX,
            dy: min(app.frame.maxY - 2, popularTab.frame.maxY + 4) - app.frame.minY
        )
        appOrigin.withOffset(topFadePoint).tap()
        appOrigin.withOffset(bottomMarginPoint).tap()
        sleep(1)
        XCTAssertTrue(newTab.exists && newTab.isSelected, "Taps on bottom nav bar margins must not open items beneath the bar")

        // 4. Stray taps on the top navigation bar over scrolled anime cards must be absorbed.
        let topTitle = app.staticTexts["topbar.title"].firstMatch
        let searchBtn = app.buttons["topbar.search"].firstMatch
        XCTAssertTrue(topTitle.waitForExistence(timeout: 5))
        XCTAssertTrue(searchBtn.waitForExistence(timeout: 5))
        topTitle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let topSpacerPoint = CGVector(
            dx: (topTitle.frame.maxX + searchBtn.frame.minX) * 0.5 - app.frame.minX,
            dy: topTitle.frame.midY - app.frame.minY
        )
        appOrigin.withOffset(topSpacerPoint).tap()
        sleep(1)
        XCTAssertTrue(newTab.exists && newTab.isSelected, "Taps on top nav bar background must not open items beneath the bar")

        // 5. Off-center tap inside a top nav bar action button must still respond immediately.
        searchBtn.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.25)).tap()
        XCTAssertTrue(app.navigationBars["Search"].waitForExistence(timeout: 10), "Off-center tap on Search action button should open Search")
    }

    @MainActor
    private func waitForArtwork(in app: XCUIApplication, screen: String) {
        let artwork = app.descendants(matching: .any)["walkthrough.\(screen).artwork"].firstMatch
        XCTAssertTrue(artwork.waitForExistence(timeout: 10))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "ready"), object: artwork)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 25), .completed, "\(screen) artwork should finish decoding")
        sleep(1) // Allow the crossfade to settle before capturing.
    }

    @MainActor
    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
