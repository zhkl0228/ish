//
//  AgentLiveActivity.swift
//  iSH
//
//  The Live Activity extension: the tabs' agents (Claude Code, Kimi Code) on
//  the Dynamic Island and the Lock Screen (AgentActivityAttributes.swift). At
//  work, sparkles and the time it has worked; stopped, a green check and the
//  time it worked; waiting, grey sparkles.
//

import ActivityKit
import SwiftUI
import WidgetKit

@main
struct AgentWidgets: WidgetBundle {
    var body: some Widget {
        AgentLiveActivity()
    }
}

extension AgentActivityAttributes.ContentState {
    // The one told of, by its agent's name (tabs may run different agents),
    // then how many more do as it does, and how many work if it stopped:
    // "Kimi stopped · 1 more stopped · 2 working", "Claude is working · 1
    // more working", "Claude is waiting · 1 more waiting". One waiting is
    // told of only while none works or stopped unseen.
    var status: String {
        switch phase {
        case .working:
            return joined("\(agent) is working", more: workingCount, "working")
        case .stopped:
            var status = joined("\(agent) stopped", more: stoppedCount, "stopped")
            if workingCount > 0 {
                status += " · \(workingCount) working"
            }
            return status
        case .waiting:
            return joined("\(agent) is waiting", more: waitingCount, "waiting")
        }
    }

    private func joined(_ first: String, more count: Int, _ doing: String) -> String {
        count > 1 ? "\(first) · \(count - 1) more \(doing)" : first
    }
}

struct StateIcon: View {
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        switch state.phase {
        case .working:
            Image(systemName: "sparkles").foregroundStyle(.orange)
        case .stopped:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .waiting:
            Image(systemName: "sparkles").foregroundStyle(.secondary)
        }
    }
}

// The time it has worked, running; once it stopped, the time it worked, as
// it was then (2026-11-28: on a foldable's upright island the check alone
// left the trailing half empty); waiting, none
struct WorkedTime: View {
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        switch state.phase {
        case .working:
            Text(state.since, style: .timer)
        case .stopped:
            let stopped = state.stopped!
            Text(timerInterval: state.since...stopped, pauseTime: stopped, countsDown: false)
                .foregroundStyle(.secondary)
        case .waiting:
            EmptyView()
        }
    }
}

// The tab told of in a row: its state's icon, its title over the status, and
// the time worked at the end. The Lock Screen's, and the expanded island's.
// The status on one line, smaller where it is too long for it: 2026-11-29,
// 856, the foldable's island expanded, folded, "Claude stopped · 1 working"
// took two, after the "·", and the card three.
struct AgentRow: View {
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 12) {
            StateIcon(state: state).font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(state.title).font(.headline).lineLimit(1)
                Text(state.status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            Spacer(minLength: 8)
            WorkedTime(state: state)
                .font(.headline)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .frame(width: 72, alignment: .trailing)
        }
    }
}

struct AgentLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentActivityAttributes.self) { context in
            AgentRow(state: context.state)
                .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                // The row alone, in the bottom region, the leading and
                // trailing ones empty. Each region is masked by a rounded
                // shape inside the island's, which cut off what was at its
                // corners (2026-11-28, the foldable's island expanded: 852,
                // the bottom region's lower left, the C of "Claude is
                // working"; 854, the trailing region's upper right, the last
                // digit of the time worked, then alone in it, the leading
                // one the icon alone, the row below them both): in from the
                // ends, the icon and the time centred on the two lines.
                DynamicIslandExpandedRegion(.bottom) {
                    AgentRow(state: context.state)
                        .padding(.horizontal, 12)
                }
            } compactLeading: {
                StateIcon(state: context.state)
            } compactTrailing: {
                // At most as wide as the region, which on a foldable's
                // island, upright at the screen's side, is narrower than the
                // 44 points it was given: 2026-11-27, folded, "0:5" and the
                // rest cut off. Small, to fit there.
                WorkedTime(state: context.state)
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 44)
            } minimal: {
                StateIcon(state: context.state)
            }
        }
    }
}
