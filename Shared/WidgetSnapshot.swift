import Foundation

public enum AppGroup {
    public static let identifier = "group.app.contax"

    public static var containerURL: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
}

public enum DeepLink {
    public static let scheme = "contax"
    public static func person(_ id: UUID) -> URL { URL(string: "contax://person/\(id.uuidString)")! }
    public static let quickAdd = URL(string: "contax://quickadd")!
    public static let scan = URL(string: "contax://scan")!
    public static let search = URL(string: "contax://search")!
    public static let forYou = URL(string: "contax://foryou")!
    public static let speak = URL(string: "contax://speak")!
    public static let nearby = URL(string: "contax://nearby")!
}

/// Lightweight data the app writes to the App Group container for widgets to read.
/// Widgets never open the CloudKit-backed store directly.
public struct WidgetSnapshot: Codable, Sendable {
    public struct Item: Codable, Hashable, Identifiable, Sendable {
        public var id: UUID
        public var name: String
        public var initials: String
        public var detail: String
        public var date: Date?
        public var symbol: String
        public init(id: UUID, name: String, initials: String, detail: String, date: Date? = nil, symbol: String) {
            self.id = id; self.name = name; self.initials = initials; self.detail = detail; self.date = date; self.symbol = symbol
        }
    }

    public var generatedAt: Date
    public var upcoming: [Item]
    public var reconnect: [Item]
    public var peopleCount: Int
    public var groupCount: Int
    public var incompleteCount: Int

    public init(generatedAt: Date = .now, upcoming: [Item] = [], reconnect: [Item] = [],
                peopleCount: Int = 0, groupCount: Int = 0, incompleteCount: Int = 0) {
        self.generatedAt = generatedAt; self.upcoming = upcoming; self.reconnect = reconnect
        self.peopleCount = peopleCount; self.groupCount = groupCount; self.incompleteCount = incompleteCount
    }

    public static var fileURL: URL { AppGroup.containerURL.appendingPathComponent("widget-snapshot.json") }

    public static func load() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }

    public func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(self) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    public static let placeholder = WidgetSnapshot(
        upcoming: [
            .init(id: UUID(), name: "Priya Shah", initials: "PS", detail: "Birthday · Tomorrow", date: .now.addingTimeInterval(86_400), symbol: "gift.fill"),
            .init(id: UUID(), name: "Gabe Ruiz", initials: "GR", detail: "Anniversary · in 4 days", date: .now.addingTimeInterval(4 * 86_400), symbol: "heart.fill")
        ],
        reconnect: [
            .init(id: UUID(), name: "Waseem Ali", initials: "WA", detail: "6 months since you talked", symbol: "arrow.triangle.2.circlepath"),
            .init(id: UUID(), name: "Prachi Rao", initials: "PR", detail: "3 months since you talked", symbol: "arrow.triangle.2.circlepath")
        ],
        peopleCount: 412, groupCount: 18, incompleteCount: 37)
}
