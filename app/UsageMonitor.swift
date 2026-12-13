import UIKit

// All guest counters and file operations run on one serial queue. At a
// transition the elapsed interval belongs to the state we are leaving.
final class UsageRecorder: @unchecked Sendable {
    private let sample: (Bool) -> UsageSample
    let history: UsageHistory
    private var previous: UsageSample?
    private var background = false

    init(history: UsageHistory, sample: @escaping (Bool) -> UsageSample) {
        self.history = history
        self.sample = sample
    }

    func checkpoint(at date: Date, background nextState: Bool, enabled: Bool, clear: Bool) throws {
        let current = sample(enabled)
        defer {
            previous = enabled ? current : nil
            background = nextState
        }
        if clear {
            try history.clear()
        } else if let previous {
            try history.record(current.deltas(since: previous), background: background, at: date)
        } else {
            // Expire old entries on launch even if recording is paused.
            try history.prepare(at: date)
        }
    }
}

@MainActor
@objc public final class UsageMonitor: NSObject, ObservableObject {
    @objc public static let shared = UsageMonitor()
    private let queue = DispatchQueue(label: "app.ish.process-usage", qos: .utility)
    private var recorder: UsageRecorder?
    private var timer: Timer?
    private var viewers = 0
    private var background = false
    private static let disabledKey = "Disable Usage History"
    @Published private(set) var enabled = !UserDefaults.standard.bool(forKey: disabledKey)
    @Published private(set) var hours: [UsageBucket] = []
    @Published private(set) var failure: String?
    @Published private(set) var lastUpdate = Date()

    @objc(startWithSampler:)
    public func start(sampler: @escaping (Bool) -> UsageSample) {
        let directory = URL.cachesDirectory.appending(path: "ProcessUsage", directoryHint: .isDirectory)
        recorder = UsageRecorder(history: UsageHistory(directory: directory), sample: sampler)
        background = UIApplication.shared.applicationState == .background
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(enteredForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(checkpoint), name: UIApplication.willTerminateNotification, object: nil)
        updateTimer()
        refresh()
    }

    @objc private func enteredBackground() {
        background = true
        checkpoint()
    }

    @objc private func enteredForeground() {
        background = false
        checkpoint()
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        guard enabled else { return }
        let timer = Timer(timeInterval: 120, target: self, selector: #selector(checkpoint), userInfo: nil, repeats: true)
        timer.tolerance = 20
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(!value, forKey: Self.disabledKey)
        updateTimer()
        refresh()
    }

    func show() {
        viewers += 1
        refresh()
    }

    func hide() {
        viewers -= 1
        if viewers == 0 { hours = [] }
    }

    @objc private func checkpoint() {
        if enabled { refresh() }
    }

    func refresh(clear: Bool = false) {
        guard let recorder else { return }
        let date = Date()
        let load = viewers > 0
        queue.async { [enabled, background] in
            do {
                try recorder.checkpoint(at: date, background: background, enabled: enabled, clear: clear)
                if load {
                    let hours = try recorder.history.load(at: date)
                    DispatchQueue.main.async {
                        guard self.viewers > 0 else { return }
                        self.hours = hours
                        self.lastUpdate = date
                        self.failure = nil
                    }
                }
            } catch {
                NSLog("Could not update process usage: %@", String(describing: error))
                DispatchQueue.main.async { self.failure = error.localizedDescription }
            }
        }
    }
}
