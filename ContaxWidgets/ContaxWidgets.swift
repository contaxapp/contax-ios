import SwiftUI
import WidgetKit

@main
struct ContaxWidgetsBundle: WidgetBundle {
    var body: some Widget {
        UpcomingDatesWidget()
        ReconnectWidget()
        QuickAddWidget()
        NetworkWidget()
        ConferenceLiveActivityWidget()
        MeetingBriefLiveActivityWidget()
        QuickAddControl()
        ScanCardControl()
        SpeakToAddControl()
        SearchControl()
        ConferenceModeControl()
    }
}

// MARK: - Timeline

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let isPlaceholder: Bool
}

struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: .now, snapshot: .placeholder, isPlaceholder: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        if context.isPreview {
            completion(SnapshotEntry(date: .now, snapshot: WidgetSnapshot.load() ?? .placeholder, isPlaceholder: WidgetSnapshot.load() == nil))
        } else {
            completion(entry())
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let midnight = Calendar.current.nextDate(after: .now, matching: DateComponents(hour: 0, minute: 1), matchingPolicy: .nextTime) ?? .now.addingTimeInterval(86_400)
        completion(Timeline(entries: [entry()], policy: .after(midnight)))
    }

    private func entry() -> SnapshotEntry {
        if let s = WidgetSnapshot.load() {
            return SnapshotEntry(date: .now, snapshot: s, isPlaceholder: false)
        }
        return SnapshotEntry(date: .now, snapshot: WidgetSnapshot(), isPlaceholder: false)
    }
}

// MARK: - Shared bits

enum WidgetPalette {
    static func gradient(for seed: String) -> LinearGradient {
        let pairs: [(Color, Color)] = [
            (.teal, .blue), (.pink, .orange), (.indigo, .purple), (.green, .mint),
            (.orange, .yellow), (.blue, .indigo), (.purple, .pink), (.mint, .teal),
        ]
        let idx = abs(seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }) % pairs.count
        return LinearGradient(colors: [pairs[idx].0, pairs[idx].1], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct InitialsAvatar: View {
    let item: WidgetSnapshot.Item
    var size: CGFloat = 32
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        ZStack {
            if mode == .fullColor {
                Circle().fill(WidgetPalette.gradient(for: item.name))
            } else {
                Circle().fill(.white.opacity(0.22))
            }
            Text(item.initials.prefix(2))
                .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.5)
        }
        .frame(width: size, height: size)
        .widgetAccentable()
    }
}

struct ItemRow: View {
    let item: WidgetSnapshot.Item
    var avatar: CGFloat = 30

    var body: some View {
        Link(destination: DeepLink.person(item.id)) {
            HStack(spacing: 10) {
                InitialsAvatar(item: item, size: avatar)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

struct WidgetHeader: View {
    let title: String
    let symbol: String
    var tint: Color = .accentColor

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(tint).widgetAccentable()
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }
}

struct EmptyWidgetMessage: View {
    let text: String
    let symbol: String
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.secondary)
            Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension View {
    func widgetBackground() -> some View {
        containerBackground(for: .widget) { Color(.systemBackground) }
    }
}

// MARK: - Upcoming dates

struct UpcomingDatesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "contax.upcoming", provider: SnapshotProvider()) { entry in
            UpcomingDatesView(entry: entry)
        }
        .configurationDisplayName("Upcoming Dates")
        .description("Birthdays and anniversaries coming up.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular, .accessoryInline, .accessoryCircular])
    }
}

struct UpcomingDatesView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    var items: [WidgetSnapshot.Item] { entry.snapshot.upcoming }

    var body: some View {
        content.widgetBackground()
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryInline:
            if let first = items.first {
                Label("\(first.name) · \(shortWhen(first))", systemImage: first.symbol)
            } else {
                Label("No upcoming dates", systemImage: "gift")
            }
        case .accessoryCircular:
            if let first = items.first {
                VStack(spacing: 0) {
                    Image(systemName: first.symbol).font(.caption)
                    Text(first.initials).font(.headline.weight(.bold))
                    Text(shortWhen(first)).font(.system(size: 9)).lineLimit(1)
                }
                .widgetURL(DeepLink.person(first.id))
            } else {
                Image(systemName: "gift")
            }
        case .accessoryRectangular:
            if let first = items.first {
                VStack(alignment: .leading, spacing: 1) {
                    Label("Upcoming", systemImage: first.symbol).font(.caption2.weight(.semibold))
                    Text(first.name).font(.headline).lineLimit(1)
                    Text(first.detail).font(.caption).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .widgetURL(DeepLink.person(first.id))
            } else {
                Label("No dates in the next month", systemImage: "gift").font(.caption)
            }
        case .systemSmall:
            VStack(alignment: .leading, spacing: 8) {
                WidgetHeader(title: "Upcoming", symbol: "gift.fill", tint: .pink)
                if let first = items.first {
                    Spacer(minLength: 0)
                    InitialsAvatar(item: first, size: 40)
                    Text(first.name).font(.headline).lineLimit(2)
                    Text(first.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                } else {
                    EmptyWidgetMessage(text: "No dates in the next month", symbol: "calendar")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .widgetURL(items.first.map { DeepLink.person($0.id) } ?? DeepLink.forYou)
        default:
            let count = family == .systemLarge ? 6 : 3
            VStack(alignment: .leading, spacing: 8) {
                WidgetHeader(title: "Upcoming dates", symbol: "gift.fill", tint: .pink)
                if items.isEmpty {
                    EmptyWidgetMessage(text: "No birthdays or anniversaries in the next 30 days", symbol: "calendar")
                } else {
                    ForEach(items.prefix(count)) { ItemRow(item: $0) }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func shortWhen(_ item: WidgetSnapshot.Item) -> String {
        guard let d = item.date else { return "" }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: .now), to: Calendar.current.startOfDay(for: d)).day ?? 0
        switch days {
        case ..<1: return "Today"
        case 1: return "Tmrw"
        default: return "\(days)d"
        }
    }
}

// MARK: - Reconnect

struct ReconnectWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "contax.reconnect", provider: SnapshotProvider()) { entry in
            ReconnectView(entry: entry)
        }
        .configurationDisplayName("Get Back in Touch")
        .description("People it's time to reconnect with.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct ReconnectView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let items = entry.snapshot.reconnect
        VStack(alignment: .leading, spacing: 8) {
            WidgetHeader(title: "Get back in touch", symbol: "arrow.triangle.2.circlepath", tint: .teal)
            if items.isEmpty {
                EmptyWidgetMessage(text: "You're all caught up", symbol: "checkmark.circle")
            } else {
                ForEach(items.prefix(family == .systemLarge ? 6 : 3)) { ReconnectRow(item: $0) }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetBackground()
    }
}

/// Row with interactive ✓ (mark contacted) and snooze buttons (iOS 17 interactive widgets).
struct ReconnectRow: View {
    let item: WidgetSnapshot.Item

    var body: some View {
        HStack(spacing: 8) {
            ItemRow(item: item)
            Button(intent: SnoozePersonIntent(personID: item.id, days: 14)) {
                Image(systemName: "moon.zzz.fill")
                    .font(.caption.weight(.semibold))
                    .frame(width: 30, height: 30)
                    .background(Color(.tertiarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Snooze \(item.name) for two weeks")
            Button(intent: MarkContactedIntent(personID: item.id)) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor, in: Circle())
                    .widgetAccentable()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Mark \(item.name) as contacted")
        }
        .invalidatableContent()
    }
}

// MARK: - Quick add

struct QuickAddWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "contax.quickadd", provider: SnapshotProvider()) { _ in
            QuickAddView()
        }
        .configurationDisplayName("Quick Add")
        .description("Add someone the moment you meet them.")
        .supportedFamilies([.systemSmall])
    }
}

struct QuickAddView: View {
    var body: some View {
        VStack(spacing: 8) {
            Link(destination: DeepLink.quickAdd) {
                Label("Add person", systemImage: "person.badge.plus")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .foregroundStyle(.white)
                    .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .widgetAccentable()
            }
            HStack(spacing: 8) {
                small(DeepLink.scan, "camera.viewfinder", "Scan card")
                small(DeepLink.search, "magnifyingglass", "Search")
            }
        }
        .widgetBackground()
    }

    private func small(_ url: URL, _ symbol: String, _ label: String) -> some View {
        Link(destination: url) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel(label)
        }
    }
}

// MARK: - Network

struct NetworkWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "contax.network", provider: SnapshotProvider()) { entry in
            NetworkView(entry: entry)
        }
        .configurationDisplayName("Your Network")
        .description("People, groups and contacts to complete.")
        .supportedFamilies([.systemSmall])
    }
}

struct NetworkView: View {
    let entry: SnapshotEntry

    var body: some View {
        let s = entry.snapshot
        VStack(alignment: .leading, spacing: 6) {
            WidgetHeader(title: "Network", symbol: "person.2.fill")
            Spacer(minLength: 0)
            Text("\(s.peopleCount)").font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                .widgetAccentable()
            Text("people").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Label("\(s.groupCount)", systemImage: "square.stack.3d.up.fill")
                Label("\(s.incompleteCount)", systemImage: "exclamationmark.circle")
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(DeepLink.forYou)
        .widgetBackground()
    }
}

#Preview(as: .systemMedium) {
    UpcomingDatesWidget()
} timeline: {
    SnapshotEntry(date: .now, snapshot: .placeholder, isPlaceholder: true)
}
