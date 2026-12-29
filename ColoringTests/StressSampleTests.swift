import XCTest
@testable import Coloring

/// The one-tap example coloring at its largest: the pages with the most regions, and a
/// child who presses it over and over. Opt-in: STRESS=1, see docs/perf.md.
@MainActor
final class StressSampleTests: StressCase {
    private func busiestPages(_ count: Int) throws -> [Page] {
        let pages = try Page.bundled().map { ($0, try $0.sampleFills().count) }
        return pages.sorted { $0.1 > $1.1 }.prefix(count).map(\.0)
    }

    private func open(_ page: Page) async throws -> (CanvasController, UIWindow) {
        let controller = CanvasController(page: page, store: ArtworkStore(root: root))
        let window = try show(controller)
        await controller.load()
        await nextTurn()
        XCTAssertTrue(controller.isLoaded)
        return (controller, window)
    }

    /// How many times ↶ works from here.
    private func undoDepth(_ controller: CanvasController) -> Int {
        var depth = 0
        while controller.canUndo {
            controller.undoLast()
            depth += 1
        }
        return depth
    }

    func testTapRedrawAndSave() async throws {
        var taps: [Double] = [], frames: [Double] = [], saves: [Double] = [], holds: [Double] = [], regions = 0
        for page in try busiestPages(5) {
            let (controller, window) = try await open(page)
            regions = max(regions, try page.sampleFills().count)
            let draw = controller.view.onDraw
            controller.view.onDraw = { layer in
                let start = CACurrentMediaTime()
                draw?(layer)
                frames.append((CACurrentMediaTime() - start) * 1000)
            }
            for run in 0..<10 {
                // A child's pace: back to back, the redraw would wait for a free drawable.
                try await settle(0.1)
                taps.append(await time { controller.fillWithSample() })
                XCTAssertTrue(controller.showsSample)
                await nextTurn()
                if run % 2 == 0 {
                    saves.append(await time { await controller.save() })
                } else {
                    holds.append(await longestHold { await controller.save() })
                }
                controller.undoLast()
                await nextTurn()
            }
            await controller.close()
            window.isHidden = true
        }
        perf("sample.regions", [("n", Double(regions))])
        perf("sample.tap", ms: taps)
        perf("sample.redraw-on-main", ms: frames)
        perf("sample.save", ms: saves)
        perf("sample.save-main-thread-held", ms: holds)
        XCTAssertGreaterThanOrEqual(frames.count, taps.count)

        let page = try busiestPages(1)[0]
        let renderer = CanvasRenderer(assets: try PageAssets.load(page, artwork: Artwork()))
        let fills = try page.sampleFills()
        await measure("sample.redraw-with-gpu", runs: 20) { redraw(renderer, fills) }
        try await measure("sample.read-json") { _ = try page.sampleFills() }
    }

    /// Every fill changed and the whole page recomposed at 720 pt @2x, GPU included.
    private func redraw(_ renderer: CanvasRenderer, _ fills: [UInt8: RGBA]) {
        for (region, color) in fills { renderer.setFill(color, region: region) }
        guard let commands = RenderContext.shared.queue.makeCommandBuffer() else { return XCTFail("no command buffer") }
        _ = renderer.refreshScreen(width: 1440, height: 1440, commands: commands)
        commands.commit()
        commands.waitUntilCompleted()
    }

    func testExampleAndUndo100Times() async throws {
        let (controller, window) = try await open(try busiestPages(1)[0])
        try await repeated("sample-undo", controller) { controller.undoLast() }
        XCTAssertFalse(controller.canUndo)
        XCTAssertFalse(controller.showsSample)
        window.isHidden = true
    }

    func testExampleAndClear100Times() async throws {
        let (controller, window) = try await open(try busiestPages(1)[0])
        try await repeated("sample-clear", controller) { controller.clearAll() }
        perf("sample-clear.undo", [("depth", Double(undoDepth(controller)))])
        window.isHidden = true
    }

    /// Neither edit counts any bytes: only the number of steps can hold the stack.
    func testExampleAndBucketFillTheUndoStack() async throws {
        let (controller, window) = try await open(try busiestPages(1)[0])
        controller.select(.bucket)
        for run in 0..<300 {
            controller.fillWithSample()
            controller.colorIndex = 1 + run % 2
            controller.view.onBegan?(.init(point: SIMD2(4, 4), time: 0))
            XCTAssertFalse(controller.showsSample)
        }
        perf("sample-bucket.undo", [("depth", Double(undoDepth(controller))), ("n", 600)])
        window.isHidden = true
    }

    private func repeated(_ name: String, _ controller: CanvasController, then: () -> Void) async throws {
        try await settle()
        let start = footprint()
        var peak = start, first = 0.0, times: [Double] = []
        for run in 1...100 {
            times.append(await time { controller.fillWithSample() })
            XCTAssertTrue(controller.showsSample)
            await nextTurn()
            times[times.count - 1] += await time { then() }
            XCTAssertFalse(controller.showsSample)
            await nextTurn()
            peak = max(peak, footprint())
            if run == 10 { first = footprint() }
        }
        perf("\(name).round", ms: times)
        try await settle()
        perf("\(name).memory", [("before_mb", start), ("round10_mb", first), ("peak_mb", peak),
                                 ("round100_mb", footprint())])
        let save = await time { await controller.close() }
        perf("\(name).save-after", [("ms", save)])
    }
}
