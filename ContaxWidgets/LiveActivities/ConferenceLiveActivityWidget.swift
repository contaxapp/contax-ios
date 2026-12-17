import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Conference Mode on the Lock Screen and in the Dynamic Island: event, time since start, people
/// added, the last person you met, and one-tap Add / Scan / End.
struct ConferenceLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ConferenceActivityAttributes.self) { context in
            ConferenceLockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(DeepLink.quickAdd)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label {
                        Text(context.attributes.eventName).lineLimit(1)
                    } icon: {
                        Image(systemName: "ticket.fill").foregroundStyle(LAStyle.event)
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text("\(context.state.peopleAdded)")
                            .font(.title2.weight(.bold)).monospacedDigit()
                            .contentTransition(.numericText())
                        Text(context.state.peopleAdded == 1 ? "person" : "people")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    if !context.state.lastAddedName.isEmpty {
                        Text("Last: \(context.state.lastAddedName)")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text(context.attributes.startedAt, style: .timer)
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ConferenceActions(compact: true)
                        .padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: "ticket.fill").foregroundStyle(LAStyle.event)
            } compactTrailing: {
                Text("\(context.state.peopleAdded)")
                    .font(.caption.weight(.bold)).monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(LAStyle.accentBright)
            } minimal: {
                ZStack {
                    Image(systemName: "ticket.fill").font(.caption2).foregroundStyle(LAStyle.event)
                }
            }
            .widgetURL(DeepLink.quickAdd)
            .keylineTint(LAStyle.event)
        }
    }
}

private struct ConferenceLockScreenView: View {
    let context: ActivityViewContext<ConferenceActivityAttributes>

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Conference Mode", systemImage: "ticket.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LAStyle.event)
                    Text(context.attributes.eventName)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                        Text(context.attributes.startedAt, style: .timer).monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 0) {
                    Text("\(context.state.peopleAdded)")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(.white)
                    Text("met so far").font(.caption2).foregroundStyle(.white.opacity(0.7))
                }
            }
            if !context.state.lastAddedName.isEmpty {
                HStack(spacing: 8) {
                    LAInitials(initials: context.state.lastAddedInitials, seed: context.state.lastAddedName, size: 24)
                    Text("Just added \(context.state.lastAddedName)")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                }
            }
            ConferenceActions(compact: false)
        }
        .padding(16)
    }
}

private struct ConferenceActions: View {
    let compact: Bool
    var body: some View {
        HStack(spacing: 8) {
            Link(destination: DeepLink.quickAdd) {
                Label("Add", systemImage: "person.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 8)
            .background(LAStyle.accent.opacity(0.9), in: Capsule())
            Link(destination: DeepLink.scan) {
                Label("Scan", systemImage: "camera.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 8)
            .background(.white.opacity(0.18), in: Capsule())
            Button(intent: EndConferenceIntent()) {
                Label("End", systemImage: "stop.fill")
                    .frame(maxWidth: compact ? 70 : .infinity)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 8)
            .background(.white.opacity(0.18), in: Capsule())
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .labelStyle(.titleAndIcon)
    }
}
