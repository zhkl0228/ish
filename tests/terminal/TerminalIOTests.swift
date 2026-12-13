@testable import GhosttyHost
import UIKit
import XCTest

@MainActor
final class TerminalIOTests: XCTestCase {
    private var window: UIWindow?

    private func attach(_ fixture: TTYFixture) async throws -> GhosttyBridge {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
        let bridge = try XCTUnwrap(fixture.bridge as? GhosttyBridge)
        let host = try XCTUnwrap(window.rootViewController?.view)
        bridge.view.frame = host.bounds.insetBy(dx: 10, dy: 90)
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
