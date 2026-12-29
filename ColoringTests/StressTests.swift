import XCTest
@testable import Coloring

/// What each step of painting, saving and opening costs on its own. Opt-in: STRESS=1,
/// see docs/perf.md. Prints one `PERF {json}` line per step and asserts nothing about speed.
@MainActor
class StressCase: XCTestCase {
    var page: Page!
    var root: URL!

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["STRESS"] != nil, "Opt-in: STRESS=1.")
        page = try XCTUnwrap(Page.bundled().first)
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// The longest the main thread went without a turn while `work` ran, in ms.
    func longestHold(_ work: @escaping @MainActor () async -> Void) async -> Double {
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

    func perf(_ name: String, _ fields: [(String, Double)]) {
        let numbers = fields.map { String(format: "\"%@\": %.2f", $0.0, $0.1) }.joined(separator: ", ")
        print("PERF {\"name\": \"\(name)\", \(numbers)}")
    }

    func perf(_ name: String, ms values: [Double]) {
        let sorted = values.sorted()
        perf(name, [("median_ms", sorted[sorted.count / 2]), ("p95_ms", sorted[(sorted.count - 1) * 95 / 100]),
                    ("max_ms", sorted[sorted.count - 1]), ("n", Double(sorted.count))])
    }

    /// `report`: the body's own number instead of how long it took.
    func measure(_ name: String, runs: Int = 10, report: Bool, _ body: () async -> Double) async {
        var values: [Double] = []
        for _ in 0..<runs { values.append(await body()) }
        perf(name, ms: values)
    }

    func measure(_ name: String, runs: Int = 10, _ body: () async throws -> Void) async rethrows {
        var times: [Double] = []
        for _ in 0..<runs { times.append(try await time(body)) }
        perf(name, ms: times)
    }

    func time(_ body: () async throws -> Void) async rethrows -> Double {
        let start = CACurrentMediaTime()
        try await body()
        return (CACurrentMediaTime() - start) * 1000
    }

    func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : .nan
    }

    func settle(_ seconds: Double = 0.3) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    /// Puts an open page on screen, so that its redraws really happen.
    func show(_ controller: CanvasController) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        controller.view.frame = CGRect(x: 0, y: 0, width: 720, height: 720)
        window.rootViewController?.view.addSubview(controller.view)
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    /// Past the redraw the canvas queued on the main queue.
    func nextTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }
}

@MainActor
final class StressTests: StressCase {
    private func paintedRenderer() throws -> CanvasRenderer {
        let renderer = CanvasRenderer(assets: try PageAssets.load(page, artwork: Artwork()))
        for (index, kind) in BrushKind.allCases.enumerated() {
            let y = Float(100 + index * 150)
            stroke(renderer, .brush(kind), from: SIMD2(60, y), to: SIMD2(1980, y + 120))
        }
        return renderer
    }

    private func stroke(_ renderer: CanvasRenderer, _ style: BrushStyle, from: SIMD2<Float>, to: SIMD2<Float>) {
        let tip = style.merge == .aboveLines ? RenderContext.shared.stampTip(Stamps.available[0])
            : RenderContext.shared.tip(for: style)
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
        var ends: [Double] = []
        await measure("end-stroke.full-page") {
            stroke(renderer, .brush(.marker), from: SIMD2(60, 60), to: SIMD2(1980, 1980))
            let start = CACurrentMediaTime()
            _ = renderer.endStroke()
            ends.append((CACurrentMediaTime() - start) * 1000)
        }
        perf("end-stroke.only", ms: ends)
        var clears: [Double] = []
        for _ in 0..<10 {
            for style in [BrushStyle.brush(.marker), .stamp] {
                stroke(renderer, style, from: SIMD2(60, 60), to: SIMD2(1980, 1980))
                _ = renderer.endStroke()
            }
            clears.append(await time { _ = renderer.clearLayers() })
        }
        perf("clear.painted-and-stamped", ms: clears)
    }

    /// How many full-page strokes ↶ can take back, and what leaving the page then writes.
    func testUndoDepth() async throws {
        for tool in [Tool.brush(.marker), .eraser] {
            let store = ArtworkStore(root: root.appendingPathComponent("\(tool)"))
            let controller = CanvasController(page: page, store: store)
            await controller.load()
            controller.size = .large
            for (kind, count) in [(Tool.brush(.marker), 1), (tool, 10)] {
                controller.select(kind)
                for _ in 0..<count {
                    controller.view.onBegan?(.init(point: SIMD2(60, 60), time: 0))
                    controller.view.onMoved?((1...60).map {
                        .init(point: SIMD2(repeating: 60 + 32 * Float($0)), time: Double($0) / 60)
                    })
                    controller.view.onEnded?()
                }
            }
            let save = await time { await controller.save() }
            var depth = 0.0
            while controller.canUndo {
                controller.undoLast()
                depth += 1
            }
            perf("undo.full-page-\(tool == .eraser ? "eraser" : "marker")", [("depth", depth), ("save_ms", save)])
            await controller.close()
        }
    }

    func testStampsAndLaunch() async throws {
        let before = footprint()
        for kind in [Stamp.Kind.emoji, .kaomoji] {
            var times: [Double] = []
            for stamp in Stamps.available where stamp.kind == kind {
                times.append(await time { _ = RenderContext.shared.stampTip(stamp) })
            }
            perf("stamp.first-use-\(kind)", ms: times)
        }
        perf("stamp.all-used", [("grown_mb", footprint() - before)])
        await measure("launch.model", runs: 5) { _ = AppModel(store: ArtworkStore(root: root)) }
        await measure("launch.page-list", runs: 5) { _ = PageCategory.bundled() }
    }

    /// Every page once, one after another, as a child leafing through all of them would.
    func testOpenEveryPage() async throws {
        let pages = Page.bundled()
        let store = ArtworkStore(root: root)
        var inits: [Double] = [], opens: [Double] = [], holds: [Double] = [], frames = 0
        var slowest = (ms: 0.0, page: "")
        var left: [() -> Bool] = []
        for (index, page) in ([pages[0]] + pages).enumerated() {
            var controller: CanvasController!
            let start = CACurrentMediaTime()
            controller = CanvasController(page: page, store: store)
            let made = (CACurrentMediaTime() - start) * 1000
            var window: UIWindow? = try show(controller)
            let draw = controller.view.onDraw
            controller.view.onDraw = { layer in
                draw?(layer)
                frames += 1
            }
            let hold = await longestHold { [controller] in
                await controller?.load()
                await self.nextTurn()
            }
            let opened = (CACurrentMediaTime() - start) * 1000
            XCTAssertTrue(controller.isLoaded, page.id)
            await controller.close()
            controller.view.removeFromSuperview()
            window?.isHidden = true
            window = nil
            left.append { [weak controller] in controller != nil }
            controller = nil
            if index == 0 { continue }
            inits.append(made)
            opens.append(opened)
            holds.append(hold)
            if opened > slowest.ms { slowest = (opened, page.id) }
            if index % 20 == 0 || index == pages.count {
                try await settle()
                perf(String(format: "open-all.footprint-after-%03d", index), [("footprint_mb", footprint())])
            }
        }
        perf("open-all.init-on-main", ms: inits)
        perf("open-all.page", ms: opens)
        perf("open-all.main-thread-held", ms: holds)
        perf("open-all.done", [("n", Double(pages.count)), ("frames", Double(frames)),
                               ("controllers_left", Double(left.filter { $0() }.count))])
        print("NOTE slowest page \(slowest.page) \(slowest.ms) ms")
        XCTAssertGreaterThanOrEqual(frames, pages.count)
    }

    /// The size of every bundled picture, on disk and decoded, and what a category costs.
    func testPictures() async throws {
        for name in ["thumb.png", "sample.png", "lineart.png", "regions.png", "sample.json"] {
            let files = Page.bundled().map { $0.directory.appendingPathComponent(name) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !files.isEmpty else { continue }
            let sizes = try files.map { Double(try Data(contentsOf: $0).count) / 1024 }
            var fields = [("n", Double(files.count)), ("total_kb", sizes.reduce(0, +)), ("max_kb", sizes.max() ?? 0)]
            if name == "thumb.png" || name == "sample.png" {
                let images = files.compactMap { UIImage(contentsOfFile: $0.path)?.cgImage }
                XCTAssertEqual(images.count, files.count)
                // An indexed picture can't be prepared; drawn, it is 4 bytes a pixel.
                let ready = files.map { UIImage(contentsOfFile: $0.path)?.preparingForDisplay()?.cgImage }
                fields += [("px", Double(images.map(\.width).max() ?? 0)),
                           ("ahead_n", Double(ready.compactMap { $0 }.count)),
                           ("decoded_kb", Double(zip(images, ready).map { image, ready in
                               ready.map { $0.bytesPerRow * $0.height } ?? image.width * image.height * 4
                           }.max() ?? 0) / 1024)]
                try await measure("decode.\(name)") {
                    let image = try Bitmap.image(at: files[0])
                    _ = Bitmap.rgbaBytes(of: image, size: image.width)
                }
            }
            perf("disk.\(name)", fields)
        }
        let model = AppModel(store: ArtworkStore(root: root))
        var times: [Double] = [], holds: [Double] = [], most = 0.0
        for category in model.categories {
            model.show(category)
            times.append(await time { await model.loadThumbnails() })
            most = max(most, Double(model.thumbnails.values.compactMap(\.cgImage)
                .reduce(0) { $0 + $1.bytesPerRow * $1.height }) / 1_048_576)
            XCTAssertEqual(model.thumbnails.count, category.pages.count)
            model.closeCategory()
            model.show(category)
            holds.append(await longestHold { await model.loadThumbnails() })
            model.closeCategory()
        }
        perf("category.thumbnails", ms: times)
        perf("category.main-thread-held", ms: holds)
        perf("category.decoded", [("max_mb", most)])
        perf("covers.decoded", [("mb", Double(model.covers.values.compactMap(\.cgImage)
            .reduce(0) { $0 + $1.bytesPerRow * $1.height }) / 1_048_576)])
    }
}
