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
        // The saved second must land past the 5 s a resume goes back and before the last 15 s of the
        // 30 s episode, which start over. No screenshots here (each takes about 5 s); the close's tap
        // pauses about 2 s after the position is read.
        let time = waitForPlayer(app, screenshot: false)
        XCTAssertTrue(waitForPosition(time, above: 7, within: 30), "playback did not pass 7 s within 30 s")
        closePlayer(app)

        // The next Play resumes where it was closed
        tapPlay(app)
        _ = waitForPlayer(app)
        let start = Double(app.staticTexts["player-start"].label)
        print("start position after reopening: \(start.map { String(format: "%.1f", $0) } ?? "none") s")
        XCTAssertGreaterThan(start ?? 0, 0, "the player did not resume from the saved position")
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

    /// The player's position label, which only the player shows (Debug builds, PlayerController.swift).
    /// Waiting for it alone: each look at a playing app takes seconds, and the episode plays meanwhile.
    private func waitForPlayer(_ app: XCUIApplication, screenshot: Bool = true) -> XCUIElement {
        let time = app.staticTexts["player-time"]
        let appeared = time.waitForExistence(timeout: 40)
        if screenshot || !appeared { attachScreenshot(of: app, named: "player-opened") }
        if !appeared { print(app.debugDescription) }
        XCTAssertTrue(appeared, "the native player did not appear")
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
