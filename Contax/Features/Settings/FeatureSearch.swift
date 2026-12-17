import SwiftUI

/// One thing Contax can do, and how to open it directly. Only Settings search uses these: every feature
/// already lives on the screen where it's used, and typing its name here is a shortcut, not a second home.
struct Feature: Identifiable {
    enum Target {
        case route(Route)
        case sheet(Sheet)
        case premium(PremiumFeature, Sheet)
        case importHistory
        case tour
    }

    var id: String { title }
    let title: String
    let blurb: String
    let symbol: String
    let tint: Color
    var keywords: [String] = []
    let target: Target
}

/// Features Settings search can find by name. Settings pages themselves are in `SettingsRegistry`.
@MainActor
enum FeatureCatalog {
    static let all: [Feature] = [
        .init(title: "Quick Add", blurb: "Type it the way you'd say it", symbol: "bolt.fill", tint: .orange, keywords: ["add", "new", "contact"], target: .sheet(.quickAdd(prefill: nil))),
        .init(title: "New contact", blurb: "Every field, from scratch", symbol: "person.crop.circle.badge.plus", tint: .blue, keywords: ["add", "create", "full"], target: .sheet(.newPerson(prefill: nil))),
        .init(title: "Scan business cards", blurb: "One card or a whole stack, read on device", symbol: "camera.viewfinder", tint: .indigo, keywords: ["scan", "camera", "ocr", "card"], target: .premium(.cardScanning, .scanCards)),
        .init(title: "Speak to add", blurb: "Say who you met and Contax fills it in", symbol: "waveform", tint: .pink, keywords: ["voice", "dictate", "talk"], target: .sheet(.speakToAdd)),
        .init(title: "Swap cards nearby", blurb: "Exchange cards with another iPhone, no internet needed", symbol: "iphone.radiowaves.left.and.right", tint: .teal, keywords: ["swap", "nearby", "exchange", "bump"], target: .sheet(.nearbySwap)),
        .init(title: "Tap an NFC card", blurb: "Read Popl, Linq, Blinq and other NFC cards", symbol: "wave.3.right", tint: .teal, keywords: ["nfc", "tag", "popl", "linq", "read"], target: .sheet(.nfcScan)),
        .init(title: "Write my NFC card", blurb: "Put your card on an NFC sticker or tag", symbol: "wave.3.right.circle", tint: .teal, keywords: ["nfc", "write", "tag", "sticker", "program"], target: .sheet(.nfcWrite)),
        .init(title: "Import from calendar event", blurb: "Add the people from a meeting", symbol: "calendar.badge.plus", tint: .red, keywords: ["calendar", "meeting", "attendees", "event"], target: .sheet(.calendarImport)),
        .init(title: "Event mode", blurb: "Everyone you meet at an event, tagged together", symbol: "ticket.fill", tint: .purple, keywords: ["event", "conference", "meetup"], target: .premium(.conferenceMode, .conference)),
        .init(title: "People map", blurb: "Everyone you know, by city", symbol: "map.fill", tint: .green, keywords: ["map", "city", "where", "location"], target: .route(.peopleMap)),
        .init(title: "Orbit", blurb: "Your whole network; who's drifting outward", symbol: "circle.dotted.circle", tint: .purple, keywords: ["network", "circles", "drift"], target: .route(.orbit)),
        .init(title: "Insights", blurb: "Who you talk to, and how often", symbol: "chart.bar.fill", tint: .blue, keywords: ["stats", "analytics", "charts", "network"], target: .route(.insights)),
        .init(title: "Year in People", blurb: "Your year, told through the people in it", symbol: "sparkles", tint: .purple, keywords: ["recap", "wrapped", "year"], target: .route(.yearInPeople)),
        .init(title: "Name practice", blurb: "Learn the names and faces you've just met", symbol: "person.crop.square.badge.camera", tint: .orange, keywords: ["names", "memory", "faces", "flashcards", "remember"], target: .route(.namePractice)),
        .init(title: "Upcoming birthdays", blurb: "Every birthday and anniversary coming up", symbol: "gift.fill", tint: .red, keywords: ["birthday", "anniversary", "dates"], target: .route(.upcoming)),
        .init(title: "Catch-up list", blurb: "People it's been a while with", symbol: "arrow.triangle.2.circlepath", tint: .teal, keywords: ["reconnect", "catch up", "drifting"], target: .route(.reconnect)),
        .init(title: "Import past history", blurb: "Calendar, WhatsApp chats, iCloud Mail", symbol: "clock.arrow.circlepath", tint: .teal, keywords: ["history", "whatsapp", "import", "mail"], target: .importHistory),
        .init(title: "Take the tour", blurb: "A quick walk through the app", symbol: "sparkles.tv", tint: .accentColor, keywords: ["tour", "help", "tutorial"], target: .tour),
    ]

    static func search(_ query: String) -> [Feature] {
        let words = query.folded.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }
        return all.filter { f in
            let hay = ([f.title, f.blurb] + f.keywords).joined(separator: " ").folded
            return words.allSatisfy { hay.contains($0) }
        }
    }
}

/// A Settings search hit that opens the feature itself.
struct FeatureRow: View {
    let feature: Feature
    @Environment(AppRouter.self) private var router

    private var label: some View {
        HStack(spacing: 12) {
            Image(systemName: feature.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(feature.tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(feature.title).foregroundStyle(.primary)
                Text(feature.blurb).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        switch feature.target {
        case .importHistory:
            NavigationLink { ImportHistoryView() } label: { label }
        case .route(let route):
            Button { router.push(route) } label: { label }.buttonStyle(.plain)
        case .sheet(let sheet):
            Button { router.sheet = sheet } label: { label }.buttonStyle(.plain)
        case .premium(let f, let sheet):
            Button { router.requirePremium(f) { router.sheet = sheet } } label: { label }.buttonStyle(.plain)
        case .tour:
            Button {
                router.tab = .forYou
                router.forYouPath = NavigationPath()
                TourController.shared.start()
            } label: { label }.buttonStyle(.plain)
        }
    }
}
