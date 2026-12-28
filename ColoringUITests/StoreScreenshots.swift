import XCTest

/// App Store screenshots, not a test: colors pages the way a child might and snaps six
/// screens on the 13-inch iPad.
@MainActor
final class StoreScreenshots: XCTestCase {
    private var app: XCUIApplication!

    // Palette.colors slots.
    private let orange = 1, yellow = 2, green = 4, pink = 8, white = 12

    func testStoreScreenshots() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launch()
        XCTAssertTrue(element("category-01-vehicles").waitForExistence(timeout: 10))
        snap("04-home")

        // The wall: five farm pages colored, the others still waiting.
        openCategory("02-farm")
        openPage("01-cow")
        colorAsExample()
        closePage()
        openPage("02-pig")
        colorAsExample()
        closePage()
        openPage("05-chick")
        colorAsExample()
        closePage()
        openPage("06-duck")
        colorAsExample()
        closePage()
        openPage("08-dog")
        colorAsExample()
        closePage()
        snap("05-wall")
        closeCategory()

        // The hero: the example coloring, then a crayon for the grass.
        openCategory("03-wild")
        openPage("01-lion")
        colorAsExample()
        app.buttons["size-2"].tap()
        stroke("crayon", color: green, from: (0.03, 0.935), to: (0.97, 0.935))
        stroke("crayon", color: nil, from: (0.03, 0.965), to: (0.97, 0.965))
        app.buttons["tool-bucket"].tap()
        app.buttons["color-\(orange)"].tap()
        snap("01-canvas")
        closePage()
        closeCategory()

        // The brushes, in the sea.
        openCategory("04-sea")
        openPage("02-whale")
        colorAsExample()
        app.buttons["size-2"].tap()
        stroke("rainbow", color: nil, from: (0.04, 0.32), to: (0.32, 0.04))
        stroke("stars", color: yellow, from: (0.70, 0.06), to: (0.96, 0.24))
        stroke("glitter", color: pink, from: (0.06, 0.42), to: (0.12, 0.80))
        stroke("watercolor", color: white, from: (0.03, 0.90), to: (0.97, 0.88))
        stroke("puffy", color: orange, from: (0.05, 0.955), to: (0.95, 0.955))
        stroke("crayon", color: green, from: (0.94, 0.86), to: (0.96, 0.52))
        snap("02-brushes")
        closePage()
        closeCategory()

        // Stamps around a dinosaur, with the picker open on the animals.
        openCategory("07-dinosaurs")
        openPage("01-t-rex")
        colorAsExample()
        app.buttons["size-2"].tap()
        stamp("🌴", group: 3, at: [(0.90, 0.60)])
        stamp("🌈", group: 3, at: [(0.70, 0.08)])
        app.buttons["size-1"].tap()
        stamp("🌸", group: 3, at: [(0.10, 0.94), (0.42, 0.95), (0.74, 0.95)])
        stamp("🌼", group: 3, at: [(0.26, 0.95), (0.58, 0.96), (0.90, 0.94)])
        stamp("⭐", group: 3, at: [(0.90, 0.10), (0.80, 0.20)])
        stamp("🦋", group: 0, at: [(0.12, 0.70)])
        app.buttons["tool-stamp"].tap()
        app.buttons["stamp-group-0"].tap()
        snap("03-stamps")
        app.buttons["tool-stamp"].tap()
        closePage()

        // The child's own color, used once and its sliders open again. Same category:
        // back on the home screen the farm card is hard to land a tap on.
        openPage("02-triceratops")
        app.buttons["tool-crayon"].tap()
        app.buttons["color-custom"].tap()
        let hue = element("custom-hue")
        XCTAssertTrue(hue.waitForExistence(timeout: 3))
        hue.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.5)).tap()
        tap(0.5, 0.5)
        drag(from: (0.06, 0.94), to: (0.94, 0.94))
        app.buttons["color-custom"].tap()
        XCTAssertTrue(hue.waitForExistence(timeout: 3))
        snap("06-colors")
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private var canvas: XCUIElement { element("canvas") }

    private func snap(_ name: String) {
        // Long enough for the home indicator to fade and a brush's name to go.
        Thread.sleep(forTimeInterval: 3)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func onScreen(_ element: XCUIElement) -> Bool {
        let window = app.windows.firstMatch.frame
        return element.exists && window.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))
    }

    private func openCategory(_ id: String) {
        let card = element("category-\(id)")
        let scroller = app.scrollViews.firstMatch
        for _ in 0..<8 where !onScreen(card) { scroller.swipeLeft() }
        for _ in 0..<8 where !onScreen(card) { scroller.swipeRight() }
        // A tap while the swipe still coasts lands on whichever card slid under it.
        Thread.sleep(forTimeInterval: 1)
        card.tap()
        XCTAssertTrue(element("category-back").waitForExistence(timeout: 5), id)
    }

    private func closeCategory() {
        app.buttons["category-back"].tap()
        XCTAssertTrue(element("settings").waitForExistence(timeout: 5))
    }

    private func openPage(_ id: String) {
        let card = element("page-\(id)")
        let scroller = app.scrollViews.firstMatch
        for _ in 0..<4 where !onScreen(card) { scroller.swipeUp() }
        Thread.sleep(forTimeInterval: 1)
        card.tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 10), id)
        // Touches before the page has loaded are dropped.
        Thread.sleep(forTimeInterval: 1.5)
    }

    private func closePage() {
        app.buttons["tool-home"].tap()
        XCTAssertTrue(element("category-back").waitForExistence(timeout: 5))
        // The fresh thumbnail lands on the card.
        Thread.sleep(forTimeInterval: 1)
    }

    private func tap(_ x: Double, _ y: Double) {
        canvas.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
    }

    private func drag(from: (Double, Double), to: (Double, Double)) {
        // Unhurried, so the brush lays down its texture the way a hand would.
        canvas.coordinate(withNormalizedOffset: CGVector(dx: from.0, dy: from.1))
            .press(forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: to.0, dy: to.1)),
                   withVelocity: XCUIGestureVelocity(700), thenHoldForDuration: 0)
    }

    private func colorAsExample() {
        app.buttons["tool-sample"].tap()
        Thread.sleep(forTimeInterval: 0.5)
    }

    private func stroke(_ brush: String, color: Int?, from: (Double, Double), to: (Double, Double)) {
        app.buttons["tool-\(brush)"].tap()
        if let color { app.buttons["color-\(color)"].tap() }
        drag(from: from, to: to)
    }

    private func stamp(_ emoji: String, group: Int, at points: [(Double, Double)]) {
        app.buttons["tool-stamp"].tap()
        app.buttons["stamp-group-\(group)"].tap()
        // A tile, not the shortcut that shows the same picture.
        let tile = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier MATCHES %@", emoji, "stamp-[0-9]+"))
            .firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 3), emoji)
        tile.tap()
        for (x, y) in points { tap(x, y) }
    }
}
