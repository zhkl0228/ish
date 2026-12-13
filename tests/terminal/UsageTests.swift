@testable import GhosttyHost
import XCTest

final class UsageTests: XCTestCase {
    private var directory: URL!
    private var history: UsageHistory!
    private let hour = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        history = UsageHistory(directory: directory, calendar: calendar)
    }

    override func tearDownWithError() throws {
        try history.clear()
    }

    private func sample(_ cpu: UInt64, _ energy: UInt64, _ times: [String: NSNumber] = [:]) -> UsageSample {
        UsageSample(cpu: cpu, energy: energy, processes: times)
    }

    func testEnergyAttributionAndMissingCounters() {
        let initial = sample(100, 200)
        let current = sample(1100, 2200, ["codex": 400, "git": 100])
        let results = current.deltas(since: initial)
        XCTAssertEqual(results["codex"], UsageAmount(cpu: 400, energy: 800))
        XCTAssertEqual(results["git"], UsageAmount(cpu: 100, energy: 200))
        let high = sample(200, 500, ["a": 100, "b": 200]).deltas(since: initial)
        XCTAssertEqual(high["a"]?.energy, 100)
        XCTAssertEqual(high["b"]?.energy, 200)
        for value in [sample(300, 0, ["a": 22]), sample(300, 200, ["a": 22]),
                      sample(10, 300, ["a": 22]), sample(300, 100, ["a": 22])] {
            XCTAssertEqual(value.deltas(since: initial)["a"], UsageAmount(cpu: 22, uncovered: 22))
        }
    }

    func testLiveShortLivedAndReusedPID() {
        _ = UsageFixture.sample(false)
        defer { _ = UsageFixture.sample(false) }
        UsageFixture.process("codex", started: 7, cpu: 100, exiting: false)
        _ = UsageFixture.sample(true)
        UsageFixture.process("codex", started: 7, cpu: 170, exiting: false)
        XCTAssertEqual(UsageFixture.sample(true), ["codex": 70])
        UsageFixture.process("codex", started: 7, cpu: 160, exiting: false)
        XCTAssertTrue(UsageFixture.sample(true).isEmpty)
        UsageFixture.process("codex", started: 7, cpu: 200, exiting: true)
        UsageFixture.process("git", started: 8, cpu: 42, exiting: true)
        UsageFixture.process("git", started: 9, cpu: 19, exiting: true)
        XCTAssertEqual(UsageFixture.sample(true), ["codex": 30, "git": 61])
        XCTAssertTrue(UsageFixture.sample(true).isEmpty)
        for i in 0..<300 {
            UsageFixture.process("cmd\(i)", started: UInt64(i), cpu: 2, exiting: true)
        }
        let all = UsageFixture.sample(true)
        XCTAssertEqual(all[""], 88)
        XCTAssertEqual(all.values.reduce(0) { $0 + $1.intValue }, 600)
    }

    func testPauseClosesTheLastLiveInterval() {
        _ = UsageFixture.sample(false)
        UsageFixture.process("node", started: 71, cpu: 15, exiting: false)
        _ = UsageFixture.sample(true)
        UsageFixture.process("node", started: 71, cpu: 95, exiting: false)
        XCTAssertEqual(UsageFixture.sample(false), ["node": 80])
        UsageFixture.process("node", started: 71, cpu: 100, exiting: true)
        XCTAssertTrue(UsageFixture.sample(true).isEmpty)
        _ = UsageFixture.sample(false)
    }

    func testForegroundBackgroundPauseAndClear() throws {
        var samples = [
            sample(1, 1), sample(101, 201, ["codex": 40]), sample(201, 401, ["codex": 20]),
            sample(301, 601, ["git": 30]), sample(401, 801, ["git": 90]),
            sample(501, 1001, ["git": 50]), sample(601, 1201, ["git": 90]),
            sample(701, 1401, ["git": 10]),
        ]
        let recorder = UsageRecorder(history: history, sample: { _ in samples.removeFirst() })
        func tick(_ bg: Bool, enabled: Bool = true, clear: Bool = false) throws {
            try recorder.checkpoint(at: hour, background: bg, enabled: enabled, clear: clear)
        }
        try tick(false)
        try tick(true)
        try tick(false)
        try tick(false, enabled: false)
        try tick(false)
        try tick(false)
        let reloaded = UsageHistory(directory: directory, calendar: history.calendar)
        let saved = try XCTUnwrap(reloaded.load(at: hour).first)
        XCTAssertEqual(saved.processes["codex"]?.foreground, UsageAmount(cpu: 40, energy: 80))
        XCTAssertEqual(saved.processes["codex"]?.background, UsageAmount(cpu: 20, energy: 40))
        XCTAssertEqual(saved.processes["git"]?.foreground, UsageAmount(cpu: 80, energy: 160))
        try tick(false, clear: true)
        XCTAssertTrue(try history.load(at: hour).isEmpty)
        try tick(false)
        XCTAssertEqual(try history.load(at: hour).first?.totals.total.cpu, 10)
    }

    func testRangeSelectionAndDaylightSaving() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T11:00:00Z"))
        let hours = [1, 2, 25].map { diff in
            UsageBucket(id: now.addingTimeInterval(Double(-diff * 3600)),
                        processes: ["git": UsageTotals(foreground: UsageAmount(cpu: UInt64(diff)))])
        }
        let day = UsageRange.hours.buckets(hours, now: now, calendar: calendar)
        XCTAssertEqual(day.count, 24)
        XCTAssertEqual(day[21].totals.total.cpu, 2)
        XCTAssertEqual(day[22].totals.total.cpu, 1)
        let ten = UsageRange.days.buckets(hours, now: now, calendar: calendar)
        XCTAssertEqual(ten.count, 10)
        XCTAssertEqual(ten[8].totals.total.cpu, 25)
        XCTAssertEqual(ten[9].totals.total.cpu, 3)
    }

    func testClockCorrectionHidesFutureHoursWithoutErasingThem() throws {
        try history.record(["codex": UsageAmount(cpu: 800)], background: false, at: hour)
        let earlier = hour.addingTimeInterval(-3600)
        try history.record(["git": UsageAmount(cpu: 10)], background: true, at: earlier)
        XCTAssertEqual(try history.load(at: earlier).map(\.totals.total.cpu), [10])
        XCTAssertEqual(try history.load(at: hour).map(\.totals.total.cpu).sorted(), [10, 800])
    }

    func testRetentionAndFootprint() throws {
        let names = Dictionary(uniqueKeysWithValues: (0..<64).map {
            (String(format: "program-%07d", $0), UsageAmount(cpu: UInt64($0 + 1), energy: 1_000_000))
        })
        let midnight = history.calendar.startOfDay(for: hour)
        let start = Date()
        for n in -1..<240 {
            let date = midnight.addingTimeInterval(Double(n * 3600))
            try history.record(names, background: false, at: date)
            try history.record(names, background: true, at: date)
        }
        let end = midnight.addingTimeInterval(239 * 3600)
        let loaded = try history.load(at: end)
        XCTAssertEqual(loaded.count, 240)
        XCTAssertEqual(loaded.first?.processes.count, 33)
        XCTAssertEqual(loaded.first?.totals.total.cpu, 4160)
        XCTAssertEqual(loaded.first?.processes[""]?.total.cpu, 1056)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let bytes = try files.reduce(0) { try $0 + $1.resourceValues(forKeys: [.fileSizeKey]).fileSize! }
        print("USAGEBENCH hours=\(files.count) bytes=\(bytes) elapsed_s=\(Date().timeIntervalSince(start))")
        XCTAssertLessThan(bytes, 2 * 1024 * 1024)
        XCTAssertTrue(try history.load(at: end.addingTimeInterval(864000)).isEmpty)
    }

    func testSamplingOverhead() {
        UsageFixture.benchmark()
    }
}
