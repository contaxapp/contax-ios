import SwiftUI

enum TouchpointFormat {
    /// Detail line for a timeline entry: the summary, plus "3 emails · Gmail · both ways" for imported touchpoints.
    static func detail(for i: Interaction) -> String {
        var parts: [String] = []
        if let s = i.summary, !s.isEmpty { parts.append(s) }
        if let source = ConnectorSource(rawValue: i.source ?? "") {
            if i.messageCount > 1 {
                let noun = i.interactionKind == .email ? "emails" : "messages"
                parts.append("\(i.messageCount) \(noun)")
            }
            switch i.direction {
            case "in": parts.append("received")
            case "out": parts.append("sent")
            case "both": parts.append("both ways")
            default: break
            }
            parts.append(source.title)
        }
        return parts.joined(separator: " · ")
    }
}

/// Per-channel touchpoint counts for the last 90 days (calls, messages, emails, meetings, video).
struct TouchpointChannelsRow: View {
    @ObservedObject var person: Person

    private var counts: [(InteractionKind, Int)] {
        let since = Calendar.current.date(byAdding: .day, value: -90, to: .now)!
        var c: [InteractionKind: Int] = [:]
        for i in person.interactionList where (i.date ?? .distantPast) >= since {
            let k = i.interactionKind
            guard [.call, .message, .email, .meeting, .video].contains(k) else { continue }
            c[k, default: 0] += max(1, Int(i.messageCount))
        }
        return [InteractionKind.call, .message, .email, .meeting, .video].compactMap { k in c[k].map { (k, $0) } }
    }

    var body: some View {
        let items = counts
        if !items.isEmpty {
            HStack(spacing: 14) {
                ForEach(items, id: \.0) { kind, n in
                    Label("\(n)", systemImage: kind.symbol)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("\(n) \(kind.title.lowercased())\(n == 1 ? "" : "s")")
                }
                Spacer()
                Text("90 days").font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }
}
