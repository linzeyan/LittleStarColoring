import XCTest
@testable import Coloring

/// What a child leaves on a page is what the page shows next time, whatever was edited
/// between saves: a save writes only the layers edited since the last one.
@MainActor
final class CanvasControllerTests: XCTestCase {
    private var root: URL!
    private var store: ArtworkStore!
    private var controller: CanvasController!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = ArtworkStore(root: root)
        controller = CanvasController(page: try XCTUnwrap(Page.bundled().first), store: store)
        await controller.load()
        XCTAssertTrue(controller.isLoaded)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func draw(_ tool: Tool, y: Float) {
        controller.select(tool)
        controller.view.onBegan?(.init(point: SIMD2(300, y), time: 0))
        controller.view.onMoved?([.init(point: SIMD2(900, y), time: 0.1)])
        controller.view.onEnded?()
    }

    private func saved() async throws -> Artwork {
        try await store.load(controller.page.id, drawing: controller.page.drawing)
    }

    private func isBlank(_ layer: [UInt8]?) -> Bool { layer.map { $0 == [UInt8](repeating: 0, count: $0.count) } ?? true }

    func testPaintSurvivesALaterStampAndItsUndo() async throws {
        draw(.brush(.marker), y: 400)
        await controller.save()
        let painted = try await saved()
        XCTAssertFalse(isBlank(painted.layer))
        XCTAssertNil(painted.stamps)

        draw(.stamp, y: 1000)
        await controller.save()
        let stamped = try await saved()
        XCTAssertEqual(stamped.layer, painted.layer)
        XCTAssertFalse(isBlank(stamped.stamps))

        controller.undoLast()
        await controller.save()
        let undone = try await saved()
        XCTAssertEqual(undone.layer, painted.layer)
        XCTAssertTrue(isBlank(undone.stamps), "the stamp that was taken back is still on disk")
    }

    func testClearedPageIsSavedBlankAndItsUndoIsSavedToo() async throws {
        draw(.brush(.marker), y: 400)
        await controller.save()
        let painted = try await saved()

        controller.clearAll()
        await controller.save()
        let cleared = try await saved()
        XCTAssertTrue(isBlank(cleared.layer))

        controller.undoLast()
        await controller.save()
        let back = try await saved()
        XCTAssertEqual(back.layer, painted.layer)
    }

    /// The example replaces a child's fills, so taking it back must return every one of them
    /// in a single ↶ — and it must never cost them what they drew.
    func testExampleColoringIsOneUndoableStepThatKeepsTheDrawing() async throws {
        draw(.brush(.marker), y: 400)
        controller.colorIndex = 0
        controller.select(.bucket)
        controller.view.onBegan?(.init(point: SIMD2(4, 4), time: 0))
        await controller.save()
        let mine = try await saved()
        XCTAssertEqual(mine.fills, [1: Palette.colors[0]])

        controller.fillWithSample()
        XCTAssertTrue(controller.showsSample)
        await controller.save()
        let example = try await saved()
        XCTAssertEqual(example.fills, try controller.page.sampleFills().filter { $0.value != .white })
        XCTAssertEqual(example.layer, mine.layer)

        controller.undoLast()
        XCTAssertFalse(controller.showsSample)
        await controller.save()
        let back = try await saved()
        XCTAssertEqual(back.fills, mine.fills)
        XCTAssertEqual(back.layer, mine.layer)
    }

    /// Before any tool is picked the side column is away, and with it the only way back.
    func testExampleColoringBringsOutUndo() {
        XCTAssertFalse(controller.sideColumnOpen)
        controller.fillWithSample()
        XCTAssertTrue(controller.sideColumnOpen)
        XCTAssertTrue(controller.canUndo)
        controller.fillWithSample()
        controller.undoLast()
        XCTAssertFalse(controller.canUndo, "a second tap on a finished example must not add a step")
    }

    /// Clearing a page nothing was drawn on kept 32 MB of blank pixels, so a child going
    /// back and forth with the example lost all but the last four steps.
    func testClearingAPageWithoutADrawingCostsOneStepOnly() {
        for _ in 0..<10 {
            controller.fillWithSample()
            controller.clearAll()
        }
        for step in 1...20 {
            guard controller.canUndo else { return XCTFail("only \(step - 1) of 20 steps could be taken back") }
            controller.undoLast()
            XCTAssertEqual(controller.showsSample, step % 2 == 1)
        }
        XCTAssertFalse(controller.canUndo)
    }

    func testErasingAPageWithoutStampsSavesNoStamps() async throws {
        draw(.brush(.marker), y: 400)
        draw(.eraser, y: 400)
        await controller.save()
        let erased = try await saved()
        XCTAssertNotNil(erased.layer)
        XCTAssertNil(erased.stamps, "a page never stamped on has a blank stamp layer on disk")
    }

    /// Blank layers are left out of an undo step; one drawn on again must not be.
    func testEveryClearCanBeTakenBackAfterDrawingAgain() async throws {
        draw(.brush(.marker), y: 400)
        draw(.stamp, y: 1000)
        await controller.save()
        let first = try await saved()

        controller.clearAll()
        draw(.stamp, y: 700)
        await controller.save()
        let second = try await saved()
        XCTAssertTrue(isBlank(second.layer))
        controller.clearAll()
        controller.clearAll()
        await controller.save()
        let bare = try await saved()
        XCTAssertTrue(isBlank(bare.layer) && isBlank(bare.stamps))

        controller.undoLast()
        controller.undoLast()
        await controller.save()
        let secondBack = try await saved()
        XCTAssertTrue(isBlank(secondBack.layer))
        XCTAssertEqual(secondBack.stamps, second.stamps)
        controller.undoLast()
        controller.undoLast()
        await controller.save()
        let firstBack = try await saved()
        XCTAssertEqual(firstBack.layer, first.layer)
        XCTAssertEqual(firstBack.stamps, first.stamps)
    }

    /// Leaving the page while the autosave is still writing: the last stroke must land.
    func testEditDuringASaveIsSavedByTheNextOne() async throws {
        draw(.brush(.marker), y: 400)
        let first = Task { await controller.save() }
        await Task.yield()
        draw(.brush(.marker), y: 1000)
        await controller.close()
        await first.value
        let layer = try await saved().layer
        let row = CanvasSpec.size * 4
        XCTAssertFalse(isBlank(layer.map { Array($0[(1000 * row)..<(1001 * row)]) }))
        XCTAssertFalse(isBlank(layer.map { Array($0[(400 * row)..<(401 * row)]) }))
    }
}
