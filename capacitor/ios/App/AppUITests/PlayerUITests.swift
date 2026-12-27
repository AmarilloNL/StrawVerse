import XCTest

// Needs the episode the workflow's download step leaves in Documents (a 60 s Big Buck Bunny MP4,
// title "CI Test") and the CI-only extension (capacitor/ios/scripts/ci-test-extension.js), which lists
// episode 2 as a stream of the runner's local HLS with an SRT and episode 3 with no working server.
// The workflow runs this after that step and reads the saved history back.
final class PlayerUITests: XCTestCase {
    func testPlayDownloadedEpisode() throws {
        let app = XCUIApplication()
        app.launch()
        openCITest(app)

        tapPlay(app)
        // The saved second must land past the 5 s a resume goes back and before the last 15 s of the
        // 60 s episode, which start over. No screenshots here (each takes about 5 s); the close's tap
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

    func testPlayStreamedEpisode() throws {
        let app = XCUIApplication()
        app.launch()
        openCITest(app)
        // With episode 1 in its history the title opens playing it (Continue Watching); close that first
        if app.staticTexts["player-time"].waitForExistence(timeout: 10) {
            closePlayer(app)
            sleep(2)
        }

        // Episode 2: its first server does not resolve, the second is the local HLS, with an SRT and an
        // intro from 0 to 5 s. Skip Intro shows until 4.5 s, so it is tapped as soon as it is there.
        tapEpisode(app, label: "SOFT SUB")
        let time = waitForPlayer(app, screenshot: false)
        let skip = app.buttons["Skip Intro"]
        let shown = skip.waitForExistence(timeout: 20)
        if !shown {
            attachScreenshot(of: app, named: "player-no-skip")
            print(app.debugDescription)
        }
        XCTAssertTrue(shown, "no Skip Intro action")
        skip.tap()
        let after = waitForPosition(time, above: 4.99, within: 3)
        print("position after Skip Intro: \(position(time).map { String(format: "%.1f", $0) } ?? "none") s")
        XCTAssertTrue(after, "Skip Intro did not move playback to 5 s")
        XCTAssertTrue(waitForPosition(time, above: (position(time) ?? 5) + 0.5, within: 10), "playback did not go on")

        // The side-loaded subtitle is in the player's legible group (Debug label, PlayerController.swift)
        let subtitles = app.staticTexts["player-subs"]
        let listed = NSPredicate(format: "label CONTAINS 'English'")
        let hasTrack = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: listed, object: subtitles)], timeout: 15)
        print("legible options: \(subtitles.exists ? subtitles.label : "none")")
        attachScreenshot(of: app, named: "player-stream")
        XCTAssertEqual(hasTrack, .completed, "the side-loaded subtitle is not a legible option")
        closePlayer(app)
        sleep(3)

        // Episode 3: no server works. The message shows and no player stays open.
        tapEpisode(app, label: "SOFT DUB")
        let message = app.alerts.staticTexts["No working server found"]
        let failed = message.waitForExistence(timeout: 60)
        attachScreenshot(of: app, named: "player-no-server")
        XCTAssertTrue(failed, "no message when every server fails")
        XCTAssertFalse(app.otherElements["native-player"].exists, "a player opened although no server works")
        app.alerts.buttons["OK"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: message)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 10), .completed, "the message did not close")
        XCTAssertFalse(app.otherElements["native-player"].exists, "a player is open after the message")
    }

    /// Home is the library and opens on its Watching tag; the title is under Downloads, the last tag,
    /// which may sit past the right edge of the tag row.
    private func openCITest(_ app: XCUIApplication) {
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
    }

    private func tapPlay(_ app: XCUIApplication) {
        tapEpisode(app, label: "PLAY", title: "Play Downloaded Episode")
    }

    /// An episode's button on the title's page, by its text or its title.
    private func tapEpisode(_ app: XCUIApplication, label: String, title: String? = nil) {
        let button = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label ==[c] %@ OR label == %@", label, title ?? "Play \(label)")).firstMatch
        var found = button.waitForExistence(timeout: 60)
        // The page loads its episode list more than once, so the first button can go away again
        for _ in 0..<3 where found {
            sleep(3)
            found = button.waitForExistence(timeout: 30)
            if found && button.isHittable { break }
        }
        if !found {
            attachScreenshot(of: app, named: "player-no-\(label.lowercased().replacingOccurrences(of: " ", with: "-"))-button")
            print(app.debugDescription)
        }
        XCTAssertTrue(found, "no \(label) button on the title's page")
        button.tap()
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
