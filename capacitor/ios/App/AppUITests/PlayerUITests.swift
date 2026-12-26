import XCTest

// Needs the episode the workflow's download step leaves in Documents (a 30 s Big Buck Bunny MP4,
// title "CI Test"); the workflow runs this after that step and reads the saved history back.
final class PlayerUITests: XCTestCase {
    func testPlayDownloadedEpisode() throws {
        let app = XCUIApplication()
        app.launch()

        // Home is the library and opens on its Watching tag; the title is under Downloads, the last tag,
        // which may sit past the right edge of the tag row
        let downloads = app.webViews.buttons.matching(NSPredicate(format: "label == 'Downloads'")).firstMatch
        XCTAssertTrue(downloads.waitForExistence(timeout: 300), "no Downloads tag on Home")
        let scrollRight = app.webViews.buttons.matching(NSPredicate(format: "label == 'Scroll right'")).firstMatch
        for _ in 0..<5 where !downloads.isHittable && scrollRight.exists {
            scrollRight.tap()
            sleep(1)
        }
        downloads.tap()
        let card = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] 'CI Test'")).firstMatch
        let shown = card.waitForExistence(timeout: 60)
        attachScreenshot(of: app, named: "player-home")
        XCTAssertTrue(shown, "the downloaded title is not in the library")
        card.tap()

        tapPlay(app)
        let time = waitForPlayer(app)
        XCTAssertTrue(waitForPosition(time, above: 2, within: 20), "playback did not pass 2 s within 20 s")
        attachScreenshot(of: app, named: "player-playing")
        // Far enough in that a resume (5 s before the saved second) can't pass for a fresh start
        XCTAssertTrue(waitForPosition(time, above: 7, within: 20), "playback did not pass 7 s")
        closePlayer(app)

        // The next Play resumes where it was closed
        tapPlay(app)
        let resumed = waitForPlayer(app)
        let first = firstPosition(resumed, within: 20)
        print("first position after reopening: \(first.map { String(format: "%.1f", $0) } ?? "none") s")
        XCTAssertGreaterThanOrEqual(first ?? 0, 2.5, "the player did not resume from the saved position")
        attachScreenshot(of: app, named: "player-resumed")
        closePlayer(app)
        // The history save on close is a request to the backend; give it time before the app is stopped
        sleep(3)
    }

    private func tapPlay(_ app: XCUIApplication) {
        let play = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label ==[c] 'PLAY' OR label == 'Play Downloaded Episode'")).firstMatch
        let found = play.waitForExistence(timeout: 60)
        if !found { attachScreenshot(of: app, named: "player-no-play-button") }
        XCTAssertTrue(found, "no Play button for the downloaded episode")
        play.tap()
    }

    /// The player's position label (Debug builds only, PlayerController.swift).
    private func waitForPlayer(_ app: XCUIApplication) -> XCUIElement {
        let player = app.otherElements["native-player"]
        let appeared = player.waitForExistence(timeout: 30)
        attachScreenshot(of: app, named: "player-opened")
        if !appeared { print(app.debugDescription) }
        XCTAssertTrue(appeared, "the native player did not appear")
        let time = app.staticTexts["player-time"]
        if !time.waitForExistence(timeout: 10) { print(app.debugDescription) }
        return time
    }

    private func position(_ time: XCUIElement) -> Double? {
        time.exists ? Double(time.label) : nil
    }

    private func waitForPosition(_ time: XCUIElement, above seconds: Double, within timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let now = position(time), now > seconds { return true }
            usleep(250_000)
        }
        print("position after \(Int(timeout)) s: \(position(time).map { String(format: "%.1f", $0) } ?? "none")")
        return false
    }

    /// The first position past the start: a resumed episode shows its saved second, a fresh start about 1 s.
    private func firstPosition(_ time: XCUIElement, within timeout: TimeInterval) -> Double? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let now = position(time), now > 0.5 { return now }
            usleep(100_000)
        }
        return nil
    }

    /// Taps the player to show its controls, then its close button; a swipe down if there is none.
    private func closePlayer(_ app: XCUIApplication) {
        let player = app.otherElements["native-player"]
        let close = app.buttons.matching(NSPredicate(format: "label IN {'Close', 'Done', 'Dismiss'}")).firstMatch
        var closed = false
        for _ in 0..<3 where !closed {
            if !(close.exists && close.isHittable) { player.tap() }
            if close.waitForExistence(timeout: 3), close.isHittable {
                close.tap()
                closed = true
            }
        }
        if !closed {
            print(app.debugDescription)
            player.swipeDown(velocity: .fast)
        }
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: player)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 10), .completed, "the player did not close")
        attachScreenshot(of: app, named: "player-closed")
    }

    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
