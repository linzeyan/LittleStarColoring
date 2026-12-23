import XCTest

/// Every screen a child spends time on, at its largest realistic load. Opt-in, driven by
/// docs/scripts/stress-ui.sh, which injects a main-thread monitor and cuts its log by the
/// marks written here. Asserts only that each screen was reached.
@MainActor
final class StressUITests: XCTestCase {
    private var app: XCUIApplication!
    private var marks: FileHandle?
    private let environment = ProcessInfo.processInfo.environment
    private let brushes = ["crayon", "marker", "watercolor", "oil", "ink", "airbrush",
                           "rainbow", "glitter", "stars", "puffy", "chalk", "pencil"]

    override func setUp() async throws {
        try XCTSkipUnless(environment["STRESS_OUT"] != nil, "Opt-in: run docs/scripts/stress-ui.sh.")
        continueAfterFailure = false
        let path = (environment["STRESS_OUT"] ?? "") + "/marks.tsv"
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        marks = FileHandle(forWritingAtPath: path)
        try marks?.seekToEnd()
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    func test1Browse() {
        launch()
        phase("home-idle", settle: 40) {}
        phase("home-scroll") {
            let home = app.scrollViews.firstMatch
            for _ in 0..<6 { home.swipeLeft(velocity: .fast) }
            for _ in 0..<6 { home.swipeRight(velocity: .fast) }
        }
        for round in 1...2 {
            phase("categories-\(round)") {
                for category in ["01-vehicles", "02-farm", "03-wild", "04-sea"] {
                    element("category-\(category)").tap()
                    XCTAssertTrue(app.buttons["category-back"].waitForExistence(timeout: 5))
                    app.swipeUp(velocity: .fast)
                    app.buttons["category-back"].tap()
                    sleep(1)
                }
            }
        }
    }

    func test2Paint() {
        launch()
        openPage("06-rocket")
        phase("canvas-idle", settle: 30) {}
        for round in 1...2 {
            for brush in brushes {
                phase("stroke-\(brush)-\(round)", settle: 3) {
                    app.buttons["tool-\(brush)"].tap()
                    if round == 1 { app.buttons["size-2"].tap() }
                    stroke(0.1, 0.1, 0.9, 0.9)
                    stroke(0.9, 0.1, 0.1, 0.9)
                }
            }
        }
        phase("fills") {
            app.buttons["tool-bucket"].tap()
            for index in 0..<20 {
                app.buttons["color-\(index % 6 + 1)"].tap()
                canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.04)).tap()
            }
        }
        phase("stamps") {
            for index in 0..<6 {
                app.buttons["tool-stamp"].tap()
                let stamp = app.buttons["stamp-\(index)"]
                XCTAssertTrue(stamp.waitForExistence(timeout: 5))
                stamp.tap()
                stroke(0.1, 0.2 + Double(index) * 0.1, 0.9, 0.2 + Double(index) * 0.1)
            }
        }
        phase("eraser") {
            app.buttons["tool-eraser"].tap()
            stroke(0.1, 0.5, 0.9, 0.5)
        }
        phase("undo") {
            let undo = app.buttons["tool-undo"]
            for _ in 0..<40 where undo.isEnabled { undo.tap() }
        }
        phase("clear") {
            app.buttons["tool-clear"].tap()
            app.buttons["restart-confirm"].tap()
        }
        phase("photo", settle: 5) {
            app.buttons["tool-save-photo"].tap()
            let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
            if alert.waitForExistence(timeout: 5) {
                alert.buttons.element(boundBy: alert.buttons.count - 1).tap()
            }
        }
        phase("canvas-idle-after", settle: 20) {}
    }

    /// Twelve pages opened, painted and left, then opened again with their artwork.
    func test3ManyPages() {
        launch()
        element("category-01-vehicles").tap()
        let pages = ["01-car", "02-bus", "03-train", "04-airplane", "05-helicopter", "06-rocket"]
        for round in 1...3 {
            phase("pages-\(round)") {
                for page in pages {
                    element("page-\(page)").tap()
                    XCTAssertTrue(canvas.waitForExistence(timeout: 10))
                    app.buttons["tool-marker"].tap()
                    stroke(0.2, 0.2, 0.8, 0.8)
                    app.buttons["tool-home"].tap()
                    XCTAssertTrue(app.buttons["category-back"].waitForExistence(timeout: 10))
                    sleep(1)
                }
            }
        }
        phase("pages-idle", settle: 20) {}
    }

    // MARK: - Driving

    private var canvas: XCUIElement { element("canvas") }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func openPage(_ page: String) {
        element("category-01-vehicles").tap()
        XCTAssertTrue(element("page-\(page)").waitForExistence(timeout: 5))
        element("page-\(page)").tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 10))
    }

    private func stroke(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
        canvas.coordinate(withNormalizedOffset: CGVector(dx: x1, dy: y1)).press(
            forDuration: 0.05, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: x2, dy: y2)),
            withVelocity: 800, thenHoldForDuration: 0)
    }

    private func launch() {
        app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launchEnvironment = [
            "DYLD_INSERT_LIBRARIES": environment["STRESS_DYLIB"] ?? "",
            "STALLMON_OUT": (environment["STRESS_OUT"] ?? "") + "/stallmon.tsv",
            "STALLMON_APP": "Coloring",
        ]
        phase("launch", settle: 3) { app.launch() }
        XCTAssertTrue(element("category-01-vehicles").waitForExistence(timeout: 15))
    }

    private func phase(_ name: String, settle: UInt32 = 2, _ body: () -> Void) {
        mark(name, "begin")
        body()
        sleep(settle)
        mark(name, "end")
    }

    private func mark(_ name: String, _ edge: String) {
        marks?.write(Data("\(Date().timeIntervalSince1970)\t\(name)\t\(edge)\n".utf8))
    }
}
