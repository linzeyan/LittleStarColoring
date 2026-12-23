import XCTest
@testable import Coloring

/// What each step of painting, saving and opening costs on its own. Opt-in: STRESS=1,
/// see docs/perf.md. Prints one `PERF` line per step and asserts nothing about speed.
@MainActor
final class StressTests: XCTestCase {
    private var page: Page!
    private var root: URL!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STRESS"] != nil, "Opt-in: STRESS=1.")
        page = try XCTUnwrap(Page.bundled().first)
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// The longest the main thread went without a turn while `work` ran, in ms.
    private func longestHold(_ work: @escaping @MainActor () async -> Void) async -> Double {
        var running = true, worst = 0.0, last = CACurrentMediaTime()
        Task {
            await work()
            running = false
        }
        while running {
            await Task.yield()
            let now = CACurrentMediaTime()
            worst = max(worst, now - last)
            last = now
        }
        return worst * 1000
    }

    /// `report`: the body's own number instead of how long it took.
    private func measure(_ name: String, runs: Int = 10, report: Bool, _ body: () async -> Double) async {
        var values: [Double] = []
        for _ in 0..<runs { values.append(await body()) }
        values.sort()
        print(String(format: "PERF %@ median=%.2f max=%.2f ms", name, values[runs / 2], values[runs - 1]))
    }

    private func measure(_ name: String, runs: Int = 10, _ body: () async throws -> Void) async rethrows {
        var times: [Double] = []
        for _ in 0..<runs {
            let start = CACurrentMediaTime()
            try await body()
            times.append((CACurrentMediaTime() - start) * 1000)
        }
        times.sort()
        print(String(format: "PERF %@ median=%.2f max=%.2f ms", name, times[runs / 2], times[runs - 1]))
    }

    private func paintedRenderer() throws -> CanvasRenderer {
        let renderer = CanvasRenderer(assets: try PageAssets.load(page, artwork: Artwork()))
        for (index, kind) in BrushKind.allCases.enumerated() {
            let y = Float(100 + index * 150)
            stroke(renderer, .brush(kind), from: SIMD2(60, y), to: SIMD2(1980, y + 120))
        }
        return renderer
    }

    private func stroke(_ renderer: CanvasRenderer, _ style: BrushStyle, from: SIMD2<Float>, to: SIMD2<Float>) {
        let tip = RenderContext.shared.tip(for: style)
        var builder = StrokeBuilder(style: style, baseSize: 96, aspect: tip.aspect, seed: 5)
        renderer.beginStroke(style: style, tip: tip, color: Palette.colors[3])
        renderer.draw(builder.begin(at: from, time: 0))
        for step in 1...60 {
            renderer.draw(builder.move(to: from + (to - from) * Float(step) / 60, time: Double(step) / 60))
        }
        renderer.draw(builder.end())
    }

    func testSave() async throws {
        let renderer = try paintedRenderer()
        _ = renderer.endStroke()
        let store = ArtworkStore(root: root)
        for layers in [Set([.paint]), Set(CanvasLayer.allCases)] {
            await measure("save.read-\(layers.count)") {
                _ = try? await renderer.read(layers, snapshotPixels: CanvasController.thumbnailPixels)
            }
            await measure("save.main-thread-held-\(layers.count)", report: true) {
                await longestHold { _ = try? await renderer.read(layers, snapshotPixels: CanvasController.thumbnailPixels) }
            }
        }
        await measure("save.drawing-hash") { _ = page.drawing }
        let paint = renderer.bytes(of: .paint), stamps = renderer.bytes(of: .stamps)
        let thumbnail = renderer.snapshot(pixels: CanvasController.thumbnailPixels)
        let drawing = page.drawing
        for layers in [[CanvasLayer.paint: paint], [.paint: paint, .stamps: stamps]] {
            try await measure("save.encode-and-write-\(layers.count)", runs: 5) {
                try await store.save(page.id, drawing: drawing, fills: [1: Palette.colors[0]], layers: layers,
                                     thumbnail: thumbnail, thumbnailSize: CanvasController.thumbnailPixels)
            }
            try await measure("open.artwork-\(layers.count)", runs: 5) {
                _ = try await store.load(page.id, drawing: drawing)
            }
        }
        let artwork = try await store.load(page.id, drawing: drawing)
        try await measure("open.page", runs: 5) { _ = try PageAssets.load(page, artwork: artwork) }
        let assets = try PageAssets.load(page, artwork: artwork)
        await measure("open.upload") { _ = CanvasRenderer(assets: assets) }
        await measure("photo.snapshot") { _ = renderer.snapshot(pixels: CanvasSpec.size) }
    }

    func testStrokes() async throws {
        let renderer = CanvasRenderer(assets: try PageAssets.load(page, artwork: Artwork()))
        for kind in BrushKind.allCases {
            await measure("stroke.\(kind)") {
                stroke(renderer, .brush(kind), from: SIMD2(60, 60), to: SIMD2(1980, 1980))
                _ = renderer.endStroke()
            }
        }
        await measure("stroke.eraser") {
            stroke(renderer, .eraser, from: SIMD2(60, 60), to: SIMD2(1980, 1980))
            _ = renderer.endStroke()
        }
        await measure("end-stroke.full-page") {
            stroke(renderer, .brush(.marker), from: SIMD2(60, 60), to: SIMD2(1980, 1980))
            let start = CACurrentMediaTime()
            _ = renderer.endStroke()
            print(String(format: "PERF end-stroke.only %.2f ms", (CACurrentMediaTime() - start) * 1000))
        }
        await measure("clear") { _ = renderer.clearLayers() }
    }

    func testStampsAndLaunch() async throws {
        let start = CACurrentMediaTime()
        for stamp in Stamps.available { _ = RenderContext.shared.stampTip(stamp) }
        let count = Double(Stamps.available.count)
        print(String(format: "PERF stamp.first-use mean=%.2f ms of %.0f", (CACurrentMediaTime() - start) * 1000 / count, count))
        await measure("launch.model", runs: 5) { _ = AppModel(store: ArtworkStore(root: root)) }
        await measure("launch.page-list", runs: 5) { _ = PageCategory.bundled() }
    }
}
