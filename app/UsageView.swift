import Charts
import SwiftUI

extension UsageMonitor {
    @objc public func viewController() -> UIViewController {
        UIHostingController(rootView: UsageView(monitor: self))
    }
}

private enum UsageMetric: String, CaseIterable {
    case cpu = "CPU Time"
    case energy = "Est. Energy"

    func value(_ amount: UsageAmount) -> Double {
        switch self {
        case .cpu: return Double(amount.cpu) / 1_000_000
        case .energy: return Double(amount.energy) / 3_600_000_000
        }
    }

    func label(_ amount: UsageAmount) -> String {
        let number = value(amount)
        switch self {
        case .cpu:
            if number >= 60 {
                return Duration.seconds(number).formatted(.units(allowed: [.hours, .minutes, .seconds], maximumUnitCount: 2))
            }
            if number > 0 && number < 0.01 { return "<0.01 s" }
            return number.formatted(.number.precision(.fractionLength(0...2))) + " s"
        case .energy:
            if amount.cpu > 0 && amount.uncovered == amount.cpu { return "—" }
            if number > 0 && number < 0.001 { return "<0.001 mWh" }
            return number.formatted(.number.precision(.fractionLength(0...3))) + " mWh"
        }
    }
}

struct UsageView: View {
    @ObservedObject var monitor: UsageMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var range = UsageRange.hours
    @State private var metric = UsageMetric.cpu
    @State private var selection: Date?
    @State private var confirmingClear = false

    private let foreground = Color.blue
    private let background = Color.orange
    private var unit: Calendar.Component { range == .hours ? .hour : .day }

    var body: some View {
        let buckets = range.buckets(monitor.hours, now: monitor.lastUpdate)
        let selected = buckets.first { Calendar.current.isDate($0.id, equalTo: selection ?? .distantPast, toGranularity: unit) }
        let summary = selected ?? buckets.reduce(into: UsageBucket(id: monitor.lastUpdate)) { $0.merge($1) }
        let total = summary.totals
        NavigationStack {
            Form {
                Section {
                    Picker("Range", selection: $range) {
                        ForEach(UsageRange.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .onChange(of: range) { selection = nil }
                    Picker("Metric", selection: $metric) {
                        ForEach(UsageMetric.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(selected.map { bucketLabel($0.id) } ?? "Total")
                                .foregroundStyle(.secondary)
                            Spacer()
                            if selected != nil {
                                Button("Show All") { selection = nil }.buttonStyle(.borderless)
                            }
                        }
                        .font(.subheadline)
                        Text(metric.label(total.total)).font(.title.bold()).monospacedDigit()
                        chart(buckets, selected: selected?.id)
                        HStack(alignment: .top) {
                            breakdown("Foreground", foreground, total.foreground)
                            Spacer()
                            breakdown("Background", background, total.background)
                        }
                    }
                    .padding(.vertical, 4)
                } footer: {
                    Text(explanation(total.total))
                }
                .pickerStyle(.segmented)
                Section("Processes") {
                    if summary.processes.isEmpty {
                        Text("No recorded CPU time in this period.").foregroundStyle(.secondary)
                    }
                    ForEach(ranked(summary), id: \.self) { name in
                        let amounts = summary.processes[name]!
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(name.isEmpty ? "Other processes" : name).fontWeight(.medium)
                                Spacer()
                                Text(metric.label(amounts.total)).monospacedDigit()
                            }
                            HStack {
                                part("Foreground", foreground, amounts.foreground)
                                Spacer()
                                part("Background", background, amounts.background)
                            }
                            .foregroundStyle(.secondary).font(.caption)
                        }
                    }
                }
                Section {
                    Toggle("Record Usage", isOn: Binding(get: { monitor.enabled }, set: monitor.setEnabled))
                    Button("Clear History", role: .destructive) { confirmingClear = true }
                    if let message = monitor.failure { Text(message).foregroundStyle(.red) }
                } footer: {
                    Text("Updates about every two minutes and when the app changes state. Keeps up to ten days of names and totals on this device. No command arguments are saved.")
                }
            }
            .navigationTitle("CPU & Energy")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { monitor.refresh() }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Clear all usage history?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Delete All Usage Data", role: .destructive) {
                    selection = nil
                    monitor.refresh(clear: true)
                }
            }
            .onAppear { monitor.show() }
            .onDisappear { monitor.hide() }
        }
    }

    private func explanation(_ amount: UsageAmount) -> String {
        if metric == .cpu {
            return "The chart shows CPU seconds across all guest threads. Foreground and background refer to iSH."
        }
        let estimate = "Estimated mWh from the app energy counter, allocated by CPU time. Excludes screen power."
        if amount.uncovered == 0 { return estimate }
        let missing = UsageMetric.cpu.label(UsageAmount(cpu: amount.uncovered))
        return "\(estimate) Energy unavailable for \(missing) of CPU time."
    }

    private func ranked(_ bucket: UsageBucket) -> [String] {
        bucket.processes.keys.sorted {
            let a = metric.value(bucket.processes[$0]!.total), b = metric.value(bucket.processes[$1]!.total)
            return a == b ? $0 < $1 : a > b
        }
    }

    private func bucketLabel(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: range == .hours ? .shortened : .omitted)
    }

    private func part(_ title: String, _ color: Color, _ amount: UsageAmount) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(metric.label(amount)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(metric.label(amount))")
    }

    private func breakdown(_ title: String, _ color: Color, _ amount: UsageAmount) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            part(title, color, amount).font(.subheadline)
        }
    }

    private func chart(_ buckets: [UsageBucket], selected: Date?) -> some View {
        Chart(buckets) { bucket in
            let values = bucket.totals
            ForEach([false, true], id: \.self) { bg in
                let amount = bg ? values.background : values.foreground
                BarMark(x: .value("Period", bucket.id, unit: unit),
                        y: .value(metric.rawValue, metric.value(amount)))
                    .foregroundStyle(bg ? background : foreground)
                    .opacity(selected == nil || bucket.id == selected ? 1 : 0.3)
                    .accessibilityLabel("\(bucketLabel(bucket.id)), \(bg ? "Background" : "Foreground")")
                    .accessibilityValue(metric.label(amount))
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: unit, count: range == .hours ? 6 : 2)) {
                AxisValueLabel(format: range == .hours ? .dateTime.hour() : .dateTime.month().day())
            }
        }
        .chartXSelection(value: $selection)
        .chartGesture { proxy in
            SpatialTapGesture().onEnded { proxy.selectXValue(at: $0.location.x) }
        }
        .frame(height: 150)
    }
}
