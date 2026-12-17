import SwiftUI

/// Contax's palette, kept to accents so the rest stays native Mac.
enum CompanionTheme {
    static let emerald = Color(red: 0x10 / 255, green: 0xB9 / 255, blue: 0x8C / 255)
    static let emeraldBright = Color(red: 0x22 / 255, green: 0xE3 / 255, blue: 0xB5 / 255)
    static let graphite = Color(red: 0x2A / 255, green: 0x2D / 255, blue: 0x33 / 255)
    static let graphiteDeep = Color(red: 0x0B / 255, green: 0x0C / 255, blue: 0x0F / 255)
    static let heroGradient = LinearGradient(colors: [graphite, graphiteDeep], startPoint: .top, endPoint: .bottom)
}

/// The privacy promises, word for word, wherever they're shown.
enum PrivacyCopy {
    static let oneLine = "Private · syncs only to your iCloud"
    static let readOnly = "Read-only: Contax never changes, sends, deletes or marks anything in Messages, WhatsApp or your call history."

    static var promises: [(symbol: String, text: String)] { promises(for: MessageSettings.load().level) }

    static func promises(for level: DataLevel) -> [(symbol: String, text: String)] {
        let what: String = switch level {
        case .metadata: "Only who, when and how often — never what you said."
        case .insights: "Message text is read only on this Mac, by \(InsightRuntime.processingCopy). Only short notes sync."
        case .fullContent: "Message text (text only) is stored encrypted in Contax. Other people's messages are included; only you can see them."
        }
        return [("lock.icloud.fill", "Stays on your devices and your private iCloud."), ("person.2.wave.2.fill", what)] + basePromises
    }

    private static let basePromises: [(symbol: String, text: String)] = [
        ("eye.slash.fill", "No Contax servers, no accounts, nobody else can see it, not even us."),
        ("doc.text.magnifyingglass", PrivacyCopy.readOnly),
        ("trash.fill", "Turn it off or delete everything anytime."),
    ]

    static let storage = "Touchpoints are saved to your private iCloud database for Contax (iCloud.app.contax, private scope), which only your Apple Account can read. Apple encrypts it in transit and at rest. If you turn on Advanced Data Protection for iCloud, it's end-to-end encrypted."

    struct SourceFields: Identifiable {
        let source: CompanionSource
        let reads: [String]
        let note: String?
        var id: CompanionSource { source }
    }

    static let fields: [SourceFields] = [
        .init(source: .messages, reads: [
            "When each message was sent and whether you sent it",
            "The phone number or email of the other person (or group members)",
            "Whether the conversation is a group",
        ], note: "Reactions (tapbacks) and system notices are skipped."),
        .init(source: .calls, reads: [
            "When each call happened, how long it lasted",
            "The other person's number or email",
            "Incoming or outgoing, answered or missed, phone or FaceTime audio/video",
        ], note: "Includes iPhone calls if “Calls from iPhone” or iCloud call history is on."),
        .init(source: .whatsapp, reads: [
            "When each message was sent and whether you sent it",
            "The other person's WhatsApp phone number (or group members')",
            "For people whose number WhatsApp hides: the name WhatsApp shows for them, only to match them",
            "Call times, durations and direction, when WhatsApp keeps them on this Mac",
        ], note: "WhatsApp for Mac only has messages from around when it was linked onward. Older history comes from a one-time chat export in Contax on iPhone."),
    ]

    /// Extra lines for each source when the level reads text.
    static func textReads(for level: DataLevel, source: CompanionSource) -> [String] {
        guard level.readsText, source != .calls else { return [] }
        let scope = "for the people you chose (Core & Circle, chosen people or everyone you message)"
        switch level {
        case .insights:
            return ["The text of one-to-one messages from the last 90 days \(scope), read in memory on this Mac by " + (InsightRuntime.hasLocalModel ? "an open model (Qwen2.5 7B) running on this Mac. The model is downloaded once from Hugging Face; that download is the only network use for insights, and your messages never leave this Mac." : "Apple's on-device model.") + " Only short notes (like “Started at Acme”) and a one-line “lately” summary are saved and synced. One-time codes, bank and delivery messages are skipped."]
        case .fullContent:
            return ["The text of your messages, one-to-one and group, \(scope), copied into Contax's encrypted message store on this Mac\(MessageSettings.load().keepOnMacOnly ? "" : " and your iCloud"). Text only — no photos, videos, voice notes or files. Other people's messages are included; only you can see them."]
        case .metadata: return []
        }
    }

    static func neverRead(for level: DataLevel) -> [String] {
        (level == .metadata ? ["Message text"] : []) + neverReadBase
    }

    static var neverRead: [String] { neverRead(for: MessageSettings.load().level) }

    private static let neverReadBase = [
        "Photos, videos, voice notes and other attachments",
        "Links, stickers and reactions",
        "What was said on calls (call contents are never recorded by macOS)",
        "Attachment names, file paths and transcriptions",
    ]
}

/// The five promises, used to open onboarding and in Settings.
struct PrivacyPromiseList: View {
    @ObservedObject var model: CompanionModel = .shared
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(PrivacyCopy.promises(for: model.messageSettings.level), id: \.text) { p in
                Label {
                    Text(p.text).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: p.symbol).foregroundStyle(CompanionTheme.emerald).frame(width: 22)
                }
            }
        }
    }
}

/// "What gets synced": a sample row that shows the whole record.
struct SyncedExampleRow: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What gets synced").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Image(systemName: "message.fill")
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(CompanionTheme.emerald, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text("Mom · 14 messages · Tue 12 Nov").font(.body.monospacedDigit())
                Spacer()
            }
            .padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text("That's the whole record. No words, no attachments.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Lock footer for the menu bar popover.
struct PrivacyFooter: View {
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                Text(PrivacyCopy.oneLine)
                Spacer()
                Text("What Contax can see").underline()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(PrivacyCopy.oneLine). What Contax can see")
    }
}

/// "What Contax can see": exactly the fields read and the ones never read.
struct WhatContaxCanSeeView: View {
    @ObservedObject var model: CompanionModel = .shared
    private var level: DataLevel { model.messageSettings.level }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Label("What Contax can see", systemImage: "lock.fill").font(.title2.weight(.semibold))
                LabeledContent("Data level", value: level.title).font(.headline)
                Text(level.summary).font(.callout).fixedSize(horizontal: false, vertical: true)
                Text(PrivacyCopy.storage).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

                ForEach(PrivacyCopy.fields) { f in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(f.reads + PrivacyCopy.textReads(for: level, source: f.source), id: \.self) { r in
                                Label(r, systemImage: "checkmark").labelStyle(BulletLabelStyle(color: CompanionTheme.emerald))
                            }
                            if let note = f.note { Text(note).font(.caption).foregroundStyle(.secondary).padding(.top, 2) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Label(f.source.title, systemImage: f.source.symbol).font(.headline)
                    }
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(PrivacyCopy.neverRead(for: level), id: \.self) { r in
                            Label(r, systemImage: "xmark").labelStyle(BulletLabelStyle(color: .secondary))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Never read", systemImage: "eye.slash").font(.headline)
                }

                Label(PrivacyCopy.readOnly, systemImage: "doc.text.magnifyingglass").font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text("Contax opens these databases read-only, from a private copy, and never changes them. It never writes to Apple Contacts. Per person it keeps one line per day (how many messages, which direction) and one per call (when, how long)." + (level == .metadata ? "" : level == .insights ? " With Insights it also keeps short notes and a “lately” line, never the messages themselves." : " With Full content it also keeps the message text, encrypted with a key in your Keychain."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
        }
        .frame(minWidth: 460, minHeight: 520)
    }
}

struct BulletLabelStyle: LabelStyle {
    var color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            configuration.icon.font(.caption.weight(.bold)).foregroundStyle(color).frame(width: 14)
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}
