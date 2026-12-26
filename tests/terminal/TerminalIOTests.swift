@testable import GhosttyHost
import IOSurface
import UIKit
import XCTest

@MainActor
final class TerminalIOTests: XCTestCase {
    private var window: UIWindow?

    private func attach(_ fixture: TTYFixture, frame: CGRect? = nil) async throws -> GhosttyBridge {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
        let bridge = try XCTUnwrap(fixture.bridge as? GhosttyBridge)
        let host = try XCTUnwrap(window.rootViewController?.view)
        bridge.view.frame = frame ?? host.bounds.insetBy(dx: 10, dy: 90)
        host.addSubview(bridge.view)
        bridge.setVisible(true)
        try await until { bridge.acceptsOutput && bridge.rows > 15 }
        return bridge
    }

    private func until(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            if ContinuousClock.now > deadline { throw TestError.timeout(file, line) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private enum TestError: Error { case timeout(StaticString, UInt) }

    private func title(_ value: String) -> Data {
        Data("\u{1b}]0;\(value)\u{7}".utf8)
    }

    // Timestamp callbacks on the main thread. These are scheduling gaps,
    // not a measurement of frames presented by the GPU.
    private var ticks: [Double] = []

    @objc private func tick(_ link: CADisplayLink) {
        ticks.append(CACurrentMediaTime())
        sampleFrame?()
    }

    private func p95(_ sample: [Double]) -> Double {
        sample.sorted()[Int(ceil(Double(sample.count) * 0.95)) - 1]
    }

    func testOnlyUserInputCancelsStartup() async throws {
        let actions: [(TTYFixture, GhosttyBridge) -> Void] = [
            { fixture, _ in fixture.sendInput(Data("a".utf8)) },
            { _, bridge in bridge.setComposition("拼") },
            { _, bridge in bridge.sendCursorKey(65, modifiers: []) },
            { _, bridge in bridge.paste("pwd") },
            { _, bridge in
                let drops = bridge.view.interactions.compactMap { $0 as? UIDropInteraction }
                let paste = drops.first?.delegate as? TerminalPaste
                paste?.receive([NSItemProvider(object: "pwd" as NSString)])
            },
        ]
        for action in actions {
            let fixture = TTYFixture()
            defer { window?.isHidden = true }
            let bridge = try await attach(fixture)
            fixture.writeOutput(Data("\u{1b}[c".utf8) + title("ready"))
            try await until { fixture.title == "ready" }
            XCTAssertFalse(fixture.hasUserInput)
            action(fixture, bridge)
            XCTAssertTrue(fixture.hasUserInput)
        }
    }

    func testStreamBenchmark() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        var titleTime = 0.0
        let reportTitle = bridge.titleChanged
        bridge.titleChanged = { value in
            titleTime = CACurrentMediaTime()
            reportTitle?(value)
        }
        let esc = "\u{1b}"
        let rows = (0..<4000).map { "\(esc)[36mrow \($0)\(esc)[0m  中文  abcdefghijklmnop\r\n" }
        let data = Data(rows.joined().utf8)
        var parts = [Data]()
        for i in stride(from: 0, to: data.count, by: 511) {
            parts.append(data.subdata(in: i..<min(i + 511, data.count)))
        }
        let chunks = parts
        let groups = stride(from: 0, to: rows.count, by: 10).map { Data(rows[$0..<$0 + 10].joined().utf8) }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        try await until { self.ticks.count >= 3 }
        func burst(_ copies: Int, round: Int) async throws -> Double {
            let marker = "burst-\(round)-\(copies)"
            let end = title(marker)
            let start = CACurrentMediaTime()
            let producer = Task.detached(priority: .userInitiated) {
                for _ in 0..<copies {
                    for chunk in chunks { fixture.writeOutput(chunk) }
                }
                fixture.writeOutput(end)
            }
            try await until { fixture.title == marker }
            await producer.value
            return (titleTime - start) * 1000
        }

        for round in 1...5 {
            let burstMS = try await burst(8, round: round)
            let begin = fixture.batches
            ticks.removeAll(keepingCapacity: true)
            let stream = Task.detached(priority: .userInitiated) {
                for chunk in groups {
                    fixture.writeOutput(chunk)
                    try await Task.sleep(for: .milliseconds(3))
                }
            }
            var echoMS = [Double]()
            // Each probe is echoed through the tty as a title notification.
            // The input and output messages stay atomic at the driver boundary.
            // Vary the interval to avoid synchronizing with the batch timer.
            for i in 0..<40 {
                try await Task.sleep(for: .milliseconds(5 + (i * 7) % 19))
                let value = "echo-\(round)-\(i)"
                let probe = title(value)
                let sent = CACurrentMediaTime()
                fixture.sendInput(probe)
                try await until { fixture.title == value }
                echoMS.append((titleTime - sent) * 1000)
            }
            try await stream.value
            let finish = "finish-\(round)"
            fixture.writeOutput(title(finish))
            try await until { fixture.title == finish }
            let gaps = zip(ticks.dropFirst(), ticks).map { ($0 - $1) * 1000 }
            let longestGap = try XCTUnwrap(gaps.max())
            let batches = fixture.batches - begin
            // A longer transfer reduces the influence of one display interval.
            let copies = 128
            let sustainedMS = try await burst(copies, round: round)
            let mibPerSecond = Double(data.count * copies) / (1024 * 1024) / (sustainedMS / 1000)
            NSLog("TTYBENCH round=%d burst_ms=%.2f echo_p95_ms=%.2f tick_p95_ms=%.2f tick_max_ms=%.2f batches=%d sustained_mib_s=%.2f",
                  round, burstMS, p95(echoMS), p95(gaps), longestGap, batches, mibPerSecond)
        }
        try await until { bridge.scrollbackText().contains("row 3999  中文") }
    }

    // Probe the queue while the producer is still writing as fast as it can.
    // Only split between complete rows so a probe cannot break UTF-8 or CSI.
    func testBacklogBenchmark() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        var titleTime = 0.0
        let reportTitle = bridge.titleChanged
        bridge.titleChanged = { value in
            titleTime = CACurrentMediaTime()
            reportTitle?(value)
        }
        let chunk = Data((0..<10).map { "\u{1b}[36mrow \($0)\u{1b}[0m  中文  abcdefghijklmnop\r\n" }.joined().utf8)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        try await until { self.ticks.count >= 3 }

        for round in 1...5 {
            ticks.removeAll(keepingCapacity: true)
            let start = CACurrentMediaTime()
            let producer = Task.detached(priority: .userInitiated) {
                var count = 0
                while !Task.isCancelled {
                    fixture.writeOutput(chunk)
                    count += 1
                }
                return count
            }
            defer { producer.cancel() }
            var echoMS = [Double]()
            var full = 0
            for i in 0..<40 {
                try await Task.sleep(for: .milliseconds(5 + (i * 7) % 19))
                let value = "loaded-\(round)-\(i)"
                let probe = title(value)
                if !bridge.acceptsOutput { full += 1 }
                let sent = CACurrentMediaTime()
                fixture.sendInput(probe)
                try await until { fixture.title == value }
                echoMS.append((titleTime - sent) * 1000)
            }
            producer.cancel()
            let count = await producer.value
            let finish = "drained-\(round)"
            fixture.writeOutput(title(finish))
            try await until { fixture.title == finish }
            let gaps = zip(ticks.dropFirst(), ticks).map { ($0 - $1) * 1000 }
            let longestGap = try XCTUnwrap(gaps.max())
            let rate = Double(count * chunk.count) / (1024 * 1024) / (titleTime - start)
            NSLog("BACKLOGBENCH round=%d full=%d echo_p95_ms=%.2f tick_p95_ms=%.2f tick_max_ms=%.2f loaded_mib_s=%.2f",
                  round, full, p95(echoMS), p95(gaps), longestGap, rate)
        }
    }

    // Use the split observed during Codex wheel redraws. The fake tty echoes
    // the first fragment so that input takes the same fast path as a key.
    // Insert the title before the final sync marker to keep the suffix intact.
    func testRedrawBenchmark() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        var titleTime = 0.0
        let reportTitle = bridge.titleChanged
        bridge.titleChanged = { value in
            titleTime = CACurrentMediaTime()
            reportTitle?(value)
        }
        let start = Data("\u{1b}[?2026h\u{1b}[?25l".utf8)
        let finish = Data("\u{1b}[?25h\u{1b}[?2026l".utf8)
        let block = Data(String(repeating: "中文 0123456789abcdefghijklmnop\r\n", count: 30).utf8)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        try await until { self.ticks.count >= 3 }

        for mode in ["follow", "wheel", "history"] {
            if mode == "history" {
                fixture.writeOutput(Data(String(repeating: "history\r\n", count: 400).utf8) + title("history"))
                try await until { fixture.title == "history" }
                bridge.performAction("scroll_to_top")
                try await until { bridge.farFromBottom }
            }
            for round in 1...3 {
                var delays = [Double]()
                let before = fixture.batches
                ticks.removeAll(keepingCapacity: true)
                for i in 0..<24 {
                    let marker = "\(mode)-\(round)-\(i)"
                    let row = Data("row \(i) 中文\r\n".utf8)
                    let deadline = ContinuousClock.now + .milliseconds(mode == "wheel" ? 50 : 20)
                    let data: Data
                    switch mode {
                    case "wheel":
                        let batches = fixture.batches
                        fixture.sendInput(start)
                        try await until { fixture.batches > batches }
                        fixture.writeOutput(block)
                        try await Task.sleep(for: .milliseconds(4))
                        data = block + block + title(marker) + finish
                    case "follow":
                        data = start + row + title(marker) + finish
                    default:
                        data = row + title(marker)
                    }
                    let sent = CACurrentMediaTime()
                    fixture.writeOutput(data)
                    try await until { fixture.title == marker }
                    delays.append((titleTime - sent) * 1000)
                    try await Task.sleep(until: deadline, clock: .continuous)
                }
                let gaps = zip(ticks.dropFirst(), ticks).map { ($0 - $1) * 1000 }
                _ = try XCTUnwrap(gaps.last)
                NSLog("REDRAWBENCH mode=%@ round=%d tail_p95_ms=%.2f tick_p95_ms=%.2f batches=%d",
                      mode, round, p95(delays), p95(gaps), fixture.batches - before)
            }
        }
        XCTAssertTrue(bridge.farFromBottom)
        bridge.performAction("scroll_to_bottom")
        try await until { !bridge.farFromBottom && bridge.scrollbackText().hasSuffix("row 23 中文") }
    }

    // A five-bit sequence number in the first row survives parsing, rendering
    // and frame coalescing. Read only the synthetic test surface, never the
    // contents of a user's terminal. A display-link sample is not scanout.
    private func stripe(_ id: Int) -> String {
        (0..<5).map { bit in
            let value = id & (1 << bit) == 0 ? 0 : 255
            return "\u{1b}[48;2;\(value);\(value);\(value)m   "
        }.joined() + "\u{1b}[0m"
    }

    private var sampleFrame: (() -> Void)?

    func testFrameBenchmark() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        let esc = "\u{1b}"
        let start = Data("\(esc)[?2026h".utf8)
        let finish = Data("\(esc)[?2026l".utf8)
        let history = (0..<4000).map { row in
            (row < 24 ? stripe(24 - row) : "") + "row \(row) 中文\r\n"
        }.joined()
        fixture.writeOutput(Data("\(esc)[?25l\(esc)[H\(history)\(esc)[H\(stripe(0))".utf8) + title("ready"))
        try await until { fixture.title == "ready" }
        try await until { bridge.view.layer.sublayers?.contains { $0.contents is IOSurface } == true }
        let layer = try XCTUnwrap(bridge.view.layer.sublayers?.first { $0.contents is IOSurface })
        let image = try XCTUnwrap(layer.contents as? IOSurface)
        // BGRA, one green sample from the middle of each three-cell stripe.
        guard image.pixelFormat == kCVPixelFormatType_32BGRA, bridge.columns > 15 else {
            throw XCTSkip("Frame sampling needs a BGRA surface at least 16 cells wide")
        }
        let width = image.width, height = image.height
        let y = height / (2 * bridge.rows)
        let xs = (0..<5).map { (6 * $0 + 3) * width / (2 * bridge.columns) }
        func readStripe(_ content: Any?) -> Int? {
            guard let surface = content as? IOSurface,
                  surface.width == width && surface.height == height,
                  surface.pixelFormat == kCVPixelFormatType_32BGRA,
                  surface.lock(options: .readOnly, seed: nil) == 0 else { return nil }
            defer { surface.unlock(options: .readOnly, seed: nil) }
            let row = surface.baseAddress.advanced(by: y * surface.bytesPerRow)
            var number = 0
            for (bit, x) in xs.enumerated() where row.load(fromByteOffset: x * 4 + 1, as: UInt8.self) > 127 {
                number |= 1 << bit
            }
            return number
        }

        var titles = [Int: Double]()
        var handoffs = [Int: Double]()
        var samples = [Int: Double]()
        var last = -1
        let reportTitle = bridge.titleChanged
        bridge.titleChanged = { value in
            if let number = Int(value) { titles[number] = CACurrentMediaTime() }
            reportTitle?(value)
        }
        let observer = layer.observe(\.contents) { layer, _ in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated {
                if let id = readStripe(layer.contents), handoffs[id] == nil { handoffs[id] = now }
            }
        }
        defer { observer.invalidate() }
        sampleFrame = {
            if let number = readStripe(layer.presentation()?.contents), number != last {
                last = number
                if samples[number] == nil { samples[number] = CACurrentMediaTime() }
            }
        }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate(); sampleFrame = nil }
        try await until { last == 0 }
        let block = Data(String(repeating: "中文 0123456789abcdefghijklmnop\r\n", count: 30).utf8)
        for mode in ["follow", "wheel", "history"] {
            for round in 1...3 {
                bridge.performAction("scroll_to_bottom")
                fixture.writeOutput(Data("\(esc)[H\(stripe(0))".utf8) + title("reset-\(round)"))
                try await until { last == 0 && fixture.title == "reset-\(round)" }
                titles.removeAll(keepingCapacity: true)
                handoffs.removeAll(keepingCapacity: true)
                samples.removeAll(keepingCapacity: true)
                ticks.removeAll(keepingCapacity: true)
                var sent = [Int: Double]()
                for id in 1...24 {
                    let deadline = ContinuousClock.now + .milliseconds(mode == "follow" ? 20 : 50)
                    if mode == "history" {
                        sent[id] = CACurrentMediaTime()
                        bridge.performAction("scroll_to_row:\(24 - id)")
                    } else {
                        var tail = Data()
                        if mode == "wheel" {
                            let before = fixture.batches
                            fixture.sendInput(start)
                            try await until { fixture.batches > before }
                            fixture.writeOutput(block)
                            try await Task.sleep(for: .milliseconds(4))
                            tail = block + block
                        } else {
                            tail = start + Data("\(esc)[\(bridge.rows);1H\r\nrow \(id) 中文".utf8)
                        }
                        tail += Data("\(esc)[H\(stripe(id))".utf8) + title(String(id)) + finish
                        sent[id] = CACurrentMediaTime()
                        fixture.writeOutput(tail)
                    }
                    try await Task.sleep(until: deadline, clock: .continuous)
                }
                try await until { last == 24 }
                func delays(_ times: [Int: Double]) -> [Double] {
                    sent.compactMap { id, time in times[id].map { ($0 - time) * 1000 } }.sorted()
                }
                let parsed = delays(titles)
                let drawn = delays(handoffs)
                let seen = delays(samples)
                let gaps = zip(ticks.dropFirst(), ticks).map { ($0 - $1) * 1000 }
                XCTAssertEqual(parsed.count, mode == "history" ? 0 : 24)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(drawn.first), 0)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(seen.first), 0)
                XCTAssertEqual(bridge.farFromBottom, mode == "history")
                _ = try XCTUnwrap(gaps.last)
                NSLog("FRAMEBENCH mode=%@ round=%d title_p95_ms=%.2f layers=%d layer_p95_ms=%.2f " +
                      "seen=%d p50_ms=%.2f p95_ms=%.2f tick_p95_ms=%.2f",
                      mode, round, parsed.isEmpty ? 0 : p95(parsed), drawn.count, p95(drawn),
                      seen.count, seen[(seen.count - 1) / 2], p95(seen), p95(gaps))
            }
        }
    }

    #if !ISH_TERMINAL_BASELINE
    func testForegroundRepaintsWithoutNewOutput() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        let scene = try XCTUnwrap(window?.windowScene)
        fixture.writeOutput(Data("still here".utf8) + title("ready"))
        try await until { fixture.title == "ready" }
        func hasFrame() -> Bool {
            bridge.view.layer.sublayers?.contains { $0.contents is IOSurface } == true
        }
        try await until { hasFrame() }
        let center = NotificationCenter.default
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        // Simulate losing the presented contents, without taking a snapshot
        // or holding a reference to the renderer's surface.
        for layer in bridge.view.layer.sublayers ?? [] where layer.contents is IOSurface {
            layer.contents = nil
        }
        XCTAssertFalse(hasFrame())
        center.post(name: UIScene.willEnterForegroundNotification, object: scene)
        center.post(name: UIScene.didActivateNotification, object: scene)
        try await until { hasFrame() }
        XCTAssertEqual(bridge.scrollbackText(), "still here")
    }

    func testBackgroundSnapshot() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try XCTUnwrap(fixture.bridge as? GhosttyBridge)
        bridge.updateStyle(TestAppearance.style(dark: true))
        // The phone's app switcher snapshots went from 48 x 39 to 112 x 38
        // and back before the foreground program saw a change in dimensions.
        let portrait = CGRect(x: 4, y: 48, width: 372, height: 592)
        let wide = CGRect(x: 4, y: 48, width: 862, height: 577)
        _ = try await attach(fixture, frame: portrait)
        let rows = bridge.rows
        let columns = bridge.columns
        let resize = bridge.resize
        var sizes = [[Int]]()
        bridge.resize = { size in
            sizes.append([size[0].intValue, size[1].intValue])
            resize?(size)
        }
        defer { bridge.resize = resize }

        let esc = "\u{1b}["
        let progress = rows - 7, footer = rows - 3
        var lines = (1 ... rows).map { "line \($0)" }
        // Kimi Code repaints only changed rows when the size is unchanged.
        func update(_ minutes: Int, _ tasks: String) -> Data {
            lines[progress] = "Working for \(minutes)m"
            lines[footer] = "Never Ask  [\(tasks)]"
            let redraw = [progress, footer].map { "\(esc)\($0 + 1);1H\(esc)2K\(lines[$0])" }.joined()
            return Data("\(esc)?2026h\(redraw)\(esc)\(rows - 4);3H\(esc)?2026l".utf8)
        }
        let screen = "\(esc)?1049h\(esc)?7l\(esc)2J\(esc)H" + lines.joined(separator: "\r\n")
        fixture.writeOutput(Data(screen.utf8) + update(10, "1 task") + title("initial"))
        try await until { fixture.title == "initial" }
        XCTAssertEqual(bridge.scrollbackText(), lines.joined(separator: "\n"))
        let cursor = bridge.cursorRect

        if UIDevice.current.userInterfaceIdiom == .phone {
            bridge.setTerminalFrame(wide, sceneState: .foregroundInactive)
            XCTAssertEqual(bridge.view.frame, portrait)
        }
        bridge.setTerminalFrame(wide, sceneState: .background)
        XCTAssertEqual(bridge.view.frame, portrait)
        bridge.setTerminalFrame(portrait, sceneState: .background)
        bridge.setTerminalFrame(portrait, sceneState: .foregroundActive)
        fixture.writeOutput(update(13, "2 tasks") + title("updated"))
        try await until { fixture.title == "updated" }
        XCTAssertEqual(bridge.scrollbackText(), lines.joined(separator: "\n"))
        XCTAssertEqual(bridge.cursorRect, cursor)
        XCTAssertTrue(sizes.isEmpty)

        // A real unfold while away must reach both Ghostty and the tty.
        bridge.setTerminalFrame(wide, sceneState: .background)
        XCTAssertEqual(bridge.view.frame, portrait)
        bridge.setTerminalFrame(wide, sceneState: .foregroundActive)
        try await until { bridge.columns > columns && bridge.rows < rows }
        XCTAssertEqual(sizes, [[bridge.columns, bridge.rows]])
    }
    #endif

    func testSpinnerRedraw() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        // npm 11.12.1 moves to column one, erases the line and writes the
        // next spinner glyph in three separate writes about every 80 ms.
        let home = Data("\u{1b}[1G".utf8)
        let erase = Data("\u{1b}[0K".utf8)
        fixture.writeOutput(Data("⠙".utf8) + title("spinner"))
        try await until { fixture.title == "spinner" }
        let cursor = bridge.cursorRect
        let start = fixture.batches
        let frames = "⠹⠸⠼⠴⠦⠧⠇⠏⠋⠙"
        for glyph in frames {
            try await Task.sleep(for: .milliseconds(80))
            fixture.writeOutput(home)
            try await Task.sleep(for: .microseconds(500))
            fixture.writeOutput(erase)
            try await Task.sleep(for: .microseconds(200))
            fixture.writeOutput(Data(String(glyph).utf8))
            try await until { bridge.scrollbackText() == String(glyph) }
            XCTAssertEqual(bridge.cursorRect, cursor)
        }
        // An extra batch can expose the cleared line or a cursor on the glyph.
        XCTAssertEqual(fixture.batches - start, UInt(frames.count))

        // On exit npm clears the spinner without writing another glyph.
        try await Task.sleep(for: .milliseconds(80))
        fixture.writeOutput(home)
        fixture.writeOutput(erase)
        try await until { bridge.scrollbackText().isEmpty && bridge.cursorRect.minX < cursor.minX }
    }

    func testSplitRedrawSurvivesTabSwitch() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        let start = Data("\u{1b}[?2026h\u{1b}[?25l".utf8)
        let finish = Data("\u{1b}[?25h\u{1b}[?2026l".utf8)
        // A redraw can cross a drain, a tab switch or both. The scheduling
        // hint must never consume any bytes or hold a partial sequence.
        fixture.writeOutput(start + Data("before ".utf8))
        try await until { fixture.batches > 0 }
        bridge.prepareForBackgroundOutput()
        fixture.writeOutput(Data("hidden ".utf8))
        fixture.writeOutput(finish + title("hidden"))
        try await until { fixture.title == "hidden" }
        window?.isHidden = true
        _ = try await attach(fixture)
        fixture.writeOutput(start + Data("after 中文".utf8))
        for byte in finish { fixture.writeOutput(Data([byte])) }
        fixture.writeOutput(title("complete"))
        try await until { fixture.title == "complete" }
        XCTAssertEqual(bridge.scrollbackText(), "before hidden after 中文")
    }

    func testEcho() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        XCTAssertTrue(fixture.lookupMatches())
        for byte in "iSH 中文".utf8 {
            fixture.sendInput(Data([byte]))
        }
        fixture.sendInput(title("done"))
        try await until { fixture.title == "done" }
        XCTAssertEqual(bridge.scrollbackText(), "iSH 中文")
    }

    func testDrainWhileMainThreadIsBusy() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try await attach(fixture)
        fixture.writeOutput(title("ready"))
        try await until { fixture.title == "ready" }

        // Block UIKit briefly. The producer must get past the 64 KiB tty
        // limit without any main-thread callback or a new surface.
        let rows = (0..<4000).map { "line \($0) 中文 0123456789" }
        let data = Data((rows.joined(separator: "\r\n") + "\r\n").utf8)
        let end = title("drained")
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            for i in stride(from: 0, to: data.count, by: 511) {
                fixture.writeOutput(data.subdata(in: i..<min(i + 511, data.count)))
            }
            fixture.writeOutput(end)
            finished.signal()
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 0.5), .success)
        fixture.hangup()
        // The title can arrive before the scrollbar reports the new row
        // count. Until then scrollbackText() only reads the initial viewport.
        let lastRow = try XCTUnwrap(rows.last)
        try await until { fixture.title == "drained" && bridge.scrollbackText().hasSuffix(lastRow) }
        let actual = bridge.scrollbackText().components(separatedBy: "\n")
        XCTAssertEqual(actual.count, rows.count)
        for (line, expected) in zip(actual, rows) where line != expected {
            XCTFail("Unexpected line \(line.debugDescription), expected \(expected.debugDescription)")
            break
        }
    }

    func testRestoredShellPrompt() async throws {
        // Restore this tab after the first one has already been displayed.
        let first = TTYFixture()
        _ = try await attach(first)
        window?.isHidden = true
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let bridge = try XCTUnwrap(fixture.bridge as? GhosttyBridge)
        bridge.updateStyle(TestAppearance.style(dark: true))
        // Zsh's first prompt on a 45-column tty, captured before the tab
        // had a view. A temporary narrower grid wraps the reverse-video '#'
        // before the carriage return can erase it.
        let esc = "\u{1b}["
        let prompt = "iPhone:~/git/ish# "
        let redraw = "\r\r\(esc)0m\(esc)27m\(esc)24m\(esc)J" + prompt
        let mark = "\(esc)1m\(esc)7m#\(esc)27m\(esc)1m\(esc)0m"
        let bytes = mark + String(repeating: " ", count: 44) + "\r " + redraw + "\(esc)K\(esc)?2004h"
        let resize = bridge.resize
        let surfaceChanged = bridge.surfaceChanged
        var readyWidths = [Int]()
        bridge.surfaceChanged = { [weak bridge] in
            if let bridge, bridge.acceptsOutput { readyWidths.append(bridge.columns) }
            surfaceChanged?()
        }
        var widths = [Int]()
        bridge.resize = { size in
            resize?(size)
            widths.append(size[0].intValue)
            fixture.writeOutput(Data(redraw.utf8) + self.title("resized-\(size[0])"))
        }
        defer {
            bridge.resize = resize
            bridge.surfaceChanged = surfaceChanged
        }
        fixture.writeOutput(Data(bytes.utf8))
        // At 3x scale this reproduces the phone's 48 x 39 grid.
        _ = try await attach(fixture, frame: CGRect(x: 4, y: 48, width: 372, height: 592))
        try await until { fixture.title == "resized-\(bridge.columns)" }
        XCTAssertGreaterThanOrEqual(bridge.columns, 45)
        XCTAssertEqual(readyWidths, [bridge.columns])
        XCTAssertEqual(widths, [bridge.columns])
        XCTAssertEqual(bridge.scrollbackText(), prompt)
        XCTAssertEqual(bridge.cursorRect.minY, 0, accuracy: 0.5)
    }

    func testShowTabWhileBackgroundPreparationIsQueued() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        // Fill the buffer before the tab is selected in this same UI turn.
        let rows = (0..<4000).map { "line \($0) 0123456789\r\n" }
        fixture.writeOutput(Data(rows.joined().utf8) + title("shown"))
        let bridge = try await attach(fixture)
        try await until { fixture.title == "shown" }
        XCTAssertTrue(bridge.view.window === window)
        bridge.performAction("scroll_to_top")
        try await until { bridge.farFromBottom }
        fixture.writeOutput(Data("more output".utf8) + title("more"))
        try await until { fixture.title == "more" }
        XCTAssertTrue(bridge.farFromBottom)
        bridge.performAction("scroll_to_bottom")
        try await until { !bridge.farFromBottom && bridge.scrollbackText().hasSuffix("more output") }
    }

    func testBackgroundConsoleAndReattach() async throws {
        let fixture = TTYFixture()
        defer { window?.isHidden = true }
        let block = Data(repeating: 13, count: 8192)
        let end = title("hidden")
        let producer = Task.detached(priority: .userInitiated) {
            fixture.writeOutput(Data("before\r\n".utf8))
            for _ in 0..<48 { fixture.writeOutput(block) }
            fixture.writeOutput(Data("after".utf8) + end)
        }
        defer { fixture.destroy() }
        try await until { fixture.title == "hidden" }
        await producer.value
        let bridge = try await attach(fixture)
        XCTAssertEqual(bridge.scrollbackText(), "before\nafter")
        bridge.prepareForBackgroundOutput()
        XCTAssertTrue(try XCTUnwrap(bridge.view.window).isHidden)
        fixture.writeOutput(Data("\r\nbackground".utf8) + title("new"))
        try await until { fixture.title == "new" }
        window?.isHidden = true
        _ = try await attach(fixture)
        XCTAssertEqual(bridge.scrollbackText(), "before\nafter\nbackground")
    }

    func testDestroyWakesBlockedWriter() {
        let fixture = TTYFixture()
        fixture.writeOutput(Data(repeating: 13, count: 65536))
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            started.signal()
            fixture.writeOutput(Data([13]))
            finished.signal()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 0.5), .success)
        XCTAssertEqual(finished.wait(timeout: .now() + 0.02), .timedOut)
        fixture.destroy()
        XCTAssertEqual(finished.wait(timeout: .now() + 0.5), .success)
        XCTAssertEqual(fixture.batches, 0)
    }
}
