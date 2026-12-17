import Foundation

/// Turns the Mac readers' neutral touchpoints into the app's `ImportedTouchpoint`s, one per person.
///
/// People are resolved here (not in the importer) so every interaction key can include the person, which
/// keeps keys deterministic across Macs and lets re-scans upsert instead of adding:
///
///  - Messages:  `macmessages:<personUUID>:<yyyy-MM-dd>` (1:1, all handles of that person summed)
///               `macmessages:<personUUID>:<yyyy-MM-dd>:in:g<chatKey>` (group, per sender)
///  - WhatsApp:  the iPhone export's scheme (`WhatsAppKeys`), so a Mac scan and an export of the
///               same chat update the same interactions: `whatsapp:<personUUID>:<yyyy-MM-dd>:<in|out>`,
///               groups `…:in:g<chatKey>` (the Mac's chat key is a hash of the group ID; an export's is a
///               hash of the chat name, so group days can't be shared between the two).
///  - Calls:     one per call record; the importer keys it `<source>:<externalID>:<personUUID>`.
///    Missed and unanswered calls are skipped: a ring isn't a conversation.
///
/// People who aren't in Contax are skipped and counted as unmatched (nothing is stored for them).
enum MacTouchpointMapper {
    static func connectorSource(_ s: CompanionSource) -> ConnectorSource {
        switch s {
        case .messages: .macMessages
        case .calls: .macCalls
        case .whatsapp: .macWhatsApp
        }
    }

    struct Output {
        var touchpoints: [ImportedTouchpoint] = []
        var unmatched = 0
    }

    static func map(_ input: [CompanionTouchpoint], resolver: PersonResolver) -> Output {
        var out = Output()
        // (key) → accumulated message touchpoint, so a person reached via a phone and an email sums up.
        var messages: [String: ImportedTouchpoint] = [:]
        var order: [String] = []

        func accumulate(_ key: String, _ make: () -> ImportedTouchpoint, count: Int, direction: ImportedTouchpoint.Direction, date: Date) {
            guard count > 0 else { return }
            if var existing = messages[key] {
                existing.count += count
                if existing.direction != direction { existing.direction = .both }
                existing.date = max(existing.date, date)
                messages[key] = existing
            } else {
                var tp = make()
                tp.count = count
                tp.direction = direction
                tp.date = date
                messages[key] = tp
                order.append(key)
            }
        }

        for tp in input {
            let people = resolver.resolve(handles: tp.handles, names: tp.names)
            guard !people.isEmpty else { out.unmatched += 1; continue }
            let source = connectorSource(tp.source)

            switch tp.channel {
            case .call, .video:
                guard tp.answered else { continue }
                let summary: String? = tp.source == .whatsapp
                    ? "WhatsApp \(tp.channel == .video ? "video call" : "call")" + (tp.durationSeconds > 0 ? " · \(InteractionImporter.durationText(tp.durationSeconds))" : "")
                    : (tp.channel == .video ? "FaceTime" + (tp.durationSeconds > 0 ? " · \(InteractionImporter.durationText(tp.durationSeconds))" : "") : nil)
                for p in people {
                    out.touchpoints.append(ImportedTouchpoint(
                        handles: [], date: tp.date, channel: tp.channel == .video ? .video : .call,
                        direction: tp.direction == .incoming ? .incoming : .outgoing, source: source,
                        externalID: tp.externalID, durationSeconds: tp.durationSeconds, personIDs: [p.uuid], summary: summary))
                }

            case .message:
                guard let day = tp.day else { continue }
                let groupSuffix = tp.isGroup ? ":in:g\(tp.groupKey ?? CompanionIDs.token(tp.externalID))" : ""
                let summary: String? = tp.isGroup ? "Group chat" : nil
                for p in people {
                    let pid = p.uuid.uuidString.lowercased()
                    func make() -> ImportedTouchpoint {
                        ImportedTouchpoint(handles: [], date: tp.date, channel: .message, direction: .incoming, source: source,
                                           externalID: "", personIDs: [p.uuid], summary: summary, upsert: true)
                    }
                    if tp.source == .whatsapp {
                        if tp.isGroup {
                            let key = WhatsAppKeys.groupKey(person: pid, day: day, chatKey: tp.groupKey ?? CompanionIDs.token(tp.externalID))
                            accumulate(key, make, count: tp.incomingCount, direction: tp.direction == .both ? .both : .incoming, date: tp.date)
                        } else {
                            accumulate(WhatsAppKeys.key(person: pid, day: day, direction: .incoming), make, count: tp.incomingCount, direction: .incoming, date: tp.date)
                            accumulate(WhatsAppKeys.key(person: pid, day: day, direction: .outgoing), make, count: tp.outgoingCount, direction: .outgoing, date: tp.date)
                        }
                    } else {
                        let key = "macmessages:\(pid):\(day)\(groupSuffix)"
                        let dir: ImportedTouchpoint.Direction = switch tp.direction {
                        case .incoming: .incoming
                        case .outgoing: .outgoing
                        case .both: .both
                        }
                        accumulate(key, make, count: tp.count, direction: dir, date: tp.date)
                    }
                }
            }
        }
        for key in order {
            guard var tp = messages[key] else { continue }
            tp.externalID = key
            out.touchpoints.append(tp)
        }
        return out
    }
}
