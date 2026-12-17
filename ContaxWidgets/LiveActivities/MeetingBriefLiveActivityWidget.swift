import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// Pre-meeting brief: who you're about to meet, how you know them, when you last talked and an opener.
struct MeetingBriefLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MeetingBriefAttributes.self) { context in
            MeetingBriefLockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.55))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(DeepLink.person(context.attributes.personID))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LAInitials(initials: context.attributes.initials, seed: context.attributes.personName, size: 40)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(context.attributes.personName).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(context.attributes.howMet).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    MeetingCountdown(startsAt: context.attributes.startsAt, phase: context.state.phase)
                        .font(.caption.weight(.semibold))
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if !context.attributes.opener.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "sparkles").foregroundStyle(LAStyle.accentBright)
                            Text(context.attributes.opener).lineLimit(2)
                        }
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                    }
                }
            } compactLeading: {
                LAInitials(initials: context.attributes.initials, seed: context.attributes.personName, size: 22)
            } compactTrailing: {
                MeetingCountdown(startsAt: context.attributes.startsAt, phase: context.state.phase)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(LAStyle.accentBright)
                    .frame(maxWidth: 52)
            } minimal: {
                LAInitials(initials: context.attributes.initials, seed: context.attributes.personName, size: 22)
            }
            .widgetURL(DeepLink.person(context.attributes.personID))
            .keylineTint(LAStyle.accent)
        }
    }
}

private struct MeetingCountdown: View {
    let startsAt: Date
    let phase: String
    var body: some View {
        if phase == "now" || startsAt <= .now {
            Text("Now")
        } else {
            Text(timerInterval: Date.now...startsAt, countsDown: true, showsHours: false)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct MeetingBriefLockScreenView: View {
    let context: ActivityViewContext<MeetingBriefAttributes>

    var body: some View {
        let a = context.attributes
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "calendar")
                Text(a.meetingTitle).lineLimit(1)
                Spacer()
                MeetingCountdown(startsAt: a.startsAt, phase: context.state.phase)
                    .fontWeight(.semibold)
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.75))

            HStack(spacing: 12) {
                LAInitials(initials: a.initials, seed: a.personName, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(a.personName).font(.headline).foregroundStyle(.white).lineLimit(1)
                        if a.othersCount > 0 {
                            Text("+\(a.othersCount)").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    if !a.subtitle.isEmpty {
                        Text(a.subtitle).font(.caption).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Button(intent: DismissMeetingBriefIntent()) {
                    Image(systemName: "xmark").font(.caption.weight(.bold))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.18), in: Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityLabel("Dismiss brief")
            }

            VStack(alignment: .leading, spacing: 4) {
                BriefLine(symbol: "sparkles.rectangle.stack", text: a.howMet)
                BriefLine(symbol: "clock.arrow.circlepath", text: a.lastTalked)
                if !a.opener.isEmpty {
                    BriefLine(symbol: "text.bubble", text: a.opener, highlight: true)
                }
            }
        }
        .padding(16)
    }
}

private struct BriefLine: View {
    let symbol: String
    let text: String
    var highlight = false
    var body: some View {
        if !text.isEmpty {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: symbol)
                    .foregroundStyle(highlight ? LAStyle.accentBright : .white.opacity(0.6))
                    .frame(width: 16)
                Text(text)
                    .foregroundStyle(.white.opacity(highlight ? 1 : 0.85))
                    .lineLimit(2)
            }
            .font(.caption)
        }
    }
}
