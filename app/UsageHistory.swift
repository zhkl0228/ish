import Foundation

// A checkpoint has cumulative app counters and guest CPU *deltas* since
// the last checkpoint, including the last threads of exited processes.
@objc public final class UsageSample: NSObject {
    let appCPU: UInt64
    let appEnergy: UInt64
    @objc public let processes: [String: NSNumber]

    @objc(initWithCPU:energy:processes:)
    public init(cpu: UInt64, energy: UInt64, processes: [String: NSNumber]) {
        appCPU = cpu
        appEnergy = energy
        self.processes = processes
    }

    func deltas(since previous: UsageSample) -> [String: UsageAmount] {
        let guestCPU = processes.values.reduce(0) { $0 + $1.uint64Value }
        let hasCounters = previous.appCPU > 0 && previous.appEnergy > 0 &&
            appCPU > previous.appCPU && appEnergy > previous.appEnergy
        // Leave UI and other native work unattributed. If the two clocks
        // disagree, never allocate more energy than the whole app used.
        return processes.mapValues { value in
            let cpu = value.uint64Value
            guard hasCounters else { return UsageAmount(cpu: cpu, uncovered: cpu) }
            let divisor = max(appCPU - previous.appCPU, guestCPU)
            let product = (appEnergy - previous.appEnergy).multipliedFullWidth(by: cpu)
            return UsageAmount(cpu: cpu, energy: divisor.dividingFullWidth(product).quotient)
        }
    }
}

struct UsageAmount: Codable, Equatable {
    var cpu: UInt64 = 0       // microseconds
    var energy: UInt64 = 0    // estimated nanojoules
    var uncovered: UInt64 = 0 // CPU time without a usable energy counter

    static func += (lhs: inout Self, rhs: Self) { lhs = lhs + rhs }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(cpu: lhs.cpu + rhs.cpu, energy: lhs.energy + rhs.energy, uncovered: lhs.uncovered + rhs.uncovered)
    }
}

struct UsageTotals: Codable, Equatable {
    var foreground = UsageAmount()
    var background = UsageAmount()
    var total: UsageAmount { foreground + background }

    static func += (lhs: inout Self, rhs: Self) { lhs = lhs + rhs }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(foreground: lhs.foreground + rhs.foreground, background: lhs.background + rhs.background)
    }
}

struct UsageBucket: Identifiable {
    let id: Date
    var processes: [String: UsageTotals] = [:]
    var totals: UsageTotals { processes.values.reduce(UsageTotals(), +) }

    mutating func merge(_ other: UsageBucket) {
        processes.merge(other.processes, uniquingKeysWith: +)
    }

    mutating func add(_ amounts: [String: UsageAmount], background: Bool) {
        for (name, amount) in amounts {
            if background {
                processes[name, default: UsageTotals()].background += amount
            } else {
                processes[name, default: UsageTotals()].foreground += amount
            }
        }
        // Empty names are reserved for the combined tail, including comm
        // values that Linux truncated in the middle of a character.
        let limit = 32
        if processes.count > limit {
            let ranked = processes.keys.filter { !$0.isEmpty }.sorted {
                let a = processes[$0]!.total.cpu, b = processes[$1]!.total.cpu
                return a == b ? $0 < $1 : a > b
            }
            for name in ranked.dropFirst(limit) {
                let removed = processes.removeValue(forKey: name)!
                processes["", default: UsageTotals()] += removed
            }
        }
    }
}

enum UsageRange: String, CaseIterable {
    case hours = "24 Hours"
    case days = "10 Days"

    func buckets(_ history: [UsageBucket], now: Date, calendar: Calendar = .current) -> [UsageBucket] {
        let component: Calendar.Component = self == .hours ? .hour : .day
        let latest = calendar.dateInterval(of: component, for: now)!.start
        let count = self == .hours ? 24 : 10
        var result = (1 - count ... 0).map {
            UsageBucket(id: calendar.date(byAdding: component, value: $0, to: latest)!)
        }
        for hour in history where hour.id <= now {
            if let index = result.lastIndex(where: { $0.id <= hour.id }) {
                result[index].merge(hour)
            }
        }
        return result
    }
}

// One small atomic write to the current hour. Expire by wall time, so
// relaunching after a long suspension cannot bring old samples back.
final class UsageHistory {
    let directory: URL
    let calendar: Calendar
    private var lastHour: Date?

    init(directory: URL, calendar: Calendar = .autoupdatingCurrent) {
        self.directory = directory
        self.calendar = calendar
    }

    @discardableResult
    func prepare(at date: Date) throws -> Date {
        let hour = calendar.dateInterval(of: .hour, for: date)!.start
        if lastHour != hour {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let oldest = calendar.date(byAdding: .day, value: -9, to: calendar.startOfDay(for: date))!
            // A clock correction can move us back into an earlier hour.
            // Keep later samples, but cap the cache even across clock or
            // time zone changes. Allow one extra hour for the end of DST.
            var kept = 0
            for (start, url) in try files().sorted(by: { $0.0 < $1.0 }) where start != hour {
                if start < oldest || kept >= 240 {
                    try FileManager.default.removeItem(at: url)
                } else {
                    kept += 1
                }
            }
            lastHour = hour
        }
        return hour
    }

    private func files() throws -> [(Date, URL)] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "plist" }
            .map { (Date(timeIntervalSince1970: Double($0.deletingPathExtension().lastPathComponent)!), $0) }
    }

    private func read(_ url: URL, start: Date) throws -> UsageBucket {
        let entries = try PropertyListDecoder().decode([String: UsageTotals].self, from: Data(contentsOf: url))
        return UsageBucket(id: start, processes: entries)
    }

    func record(_ amounts: [String: UsageAmount], background: Bool, at date: Date) throws {
        let start = try prepare(at: date)
        guard !amounts.isEmpty else { return }
        let url = directory.appendingPathComponent("\(Int(start.timeIntervalSince1970)).plist")
        var bucket = FileManager.default.fileExists(atPath: url.path)
            ? try read(url, start: start) : UsageBucket(id: start)
        bucket.add(amounts, background: background)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(bucket.processes).write(to: url, options: .atomic)
    }

    func load(at date: Date) throws -> [UsageBucket] {
        let hour = try prepare(at: date)
        return try files().filter { $0.0 <= hour }.map { try read($0.1, start: $0.0) }
    }

    func clear() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        lastHour = nil
    }
}
