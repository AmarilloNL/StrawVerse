import XCTest

// The Cloudflare verification sheet against our own stand-in page (capacitor/ios/scripts/cf-test-page.py),
// which the workflow serves on port 18547; never a real Cloudflare page. The test asks the backend for a
// check the way the GUI's ensureCfBypass does (POST /api/cf-bypass), so the request takes the real path:
// backend → GUI (cf-bypass-request) → CloudflareBypass.bypass → the sheet. The workflow reads the saved
// cookies back afterwards.
final class VerificationUITests: XCTestCase {
    private let backend = "http://127.0.0.1:9545"

    func testVerificationSheet() throws {
        let app = XCUIApplication()
        app.launch()
        // The GUI listens for cf-bypass-request once its UI is up
        let discover = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Discover'")).firstMatch
        XCTAssertTrue(discover.waitForExistence(timeout: 300), "the StrawVerse UI did not appear")

        // Passing the page's check closes the sheet, and the backend's wait ends with the new cookie
        var check = openSheet(app, for: "http://127.0.0.1:18547/")
        let button = app.webViews.buttons["Pass the check"]
        let loaded = button.waitForExistence(timeout: 30)
        attachScreenshot(of: app, named: "verification-sheet")
        XCTAssertTrue(loaded, "the check page did not load in the sheet")
        check = keepWaiting(check, for: "http://127.0.0.1:18547/")
        button.tap()
        XCTAssertTrue(waitUntilGone(app.navigationBars["Verification"], timeout: 30), "the sheet did not close after the check")
        let passed = check.result(timeout: 30)
        print("check passed: \(passed?["success"] as? Bool ?? false)")
        XCTAssertEqual(passed?["success"] as? Bool, true, "the backend did not get the cookie")

        // Close cancels: the backend's wait ends at once with "cancelled", and nothing is saved
        check = openSheet(app, for: "http://localhost:18547/")
        attachScreenshot(of: app, named: "verification-sheet-close")
        check = keepWaiting(check, for: "http://localhost:18547/")
        app.navigationBars["Verification"].buttons["Close"].tap()
        XCTAssertTrue(waitUntilGone(app.navigationBars["Verification"], timeout: 10), "the sheet did not close")
        let cancelled = check.result(timeout: 10)
        print("check after Close: \(cancelled?["reason"] as? String ?? "no answer")")
        XCTAssertEqual(cancelled?["reason"] as? String, "cancelled", "the backend's wait did not end with cancelled")
        XCTAssertFalse(app.navigationBars["Verification"].exists, "a sheet is open after Close")
        // The cookie save is a request to the backend; give it time before the app is stopped
        sleep(3)
    }

    /// Asks the backend for a check until the sheet shows (the GUI may still be connecting).
    private func openSheet(_ app: XCUIApplication, for url: String) -> Check {
        let sheet = app.navigationBars["Verification"]
        var check = Check(backend, url)
        for _ in 0..<6 where !sheet.waitForExistence(timeout: 20) {
            check = Check(backend, url)
        }
        if !sheet.exists { attachScreenshot(of: app, named: "verification-no-sheet") }
        XCTAssertTrue(sheet.exists, "the verification sheet did not appear")
        return check
    }

    /// The backend waits 15 s per request; a new request while the sheet is open shows no second sheet
    /// (one per domain) and waits on the same check.
    private func keepWaiting(_ check: Check, for url: String) -> Check {
        check.isDone ? Check(backend, url) : check
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [gone], timeout: timeout) == .completed
    }

    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// One POST /api/cf-bypass, answered when the backend's wait ends: its `result` object.
private final class Check {
    private let done = DispatchSemaphore(value: 0)
    private var answer: [String: Any]?
    private(set) var isDone = false

    init(_ backend: String, _ url: String) {
        var request = URLRequest(url: URL(string: backend + "/api/cf-bypass")!, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["args": [url]])
        URLSession.shared.dataTask(with: request) { [self] data, _, _ in
            answer = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["result"] as? [String: Any]
            isDone = true
            done.signal()
        }.resume()
    }

    func result(timeout: TimeInterval) -> [String: Any]? {
        guard done.wait(timeout: .now() + timeout) == .success else { return nil }
        done.signal()
        return answer
    }
}
