import XCTest

// Needs the extension the workflow installs through the backend API before this runs.
final class SearchUITests: XCTestCase {
    // A public anime title; the latest-episodes list Discover opens with is unlikely to hold it.
    private let term = "Cowboy Bebop"

    func testSearchShowsResults() throws {
        let app = XCUIApplication()
        app.launch()

        // The tab bar appears once the backend is up and the start page has handed over to the UI.
        let discover = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Discover'")).firstMatch
        XCTAssertTrue(discover.waitForExistence(timeout: 300), "the StrawVerse UI did not appear")
        attachScreenshot(of: app, named: "home")
        discover.tap()

        let field = app.webViews.textFields
            .matching(NSPredicate(format: "placeholderValue BEGINSWITH 'Search'")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 60), "no search field on Discover")
        field.tap()
        field.typeText(term + "\n")

        // A result card (its poster's alt text or its title), not the search field holding the term
        let result = app.webViews.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS[c] 'bebop' AND elementType != %d",
            XCUIElement.ElementType.textField.rawValue
        )).firstMatch
        let found = result.waitForExistence(timeout: 120)
        attachScreenshot(of: app, named: "search")
        XCTAssertTrue(found, "no search result card appeared")
    }

    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
