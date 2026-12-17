import AppIntents
import CoreData
import CoreSpotlight
import CoreTransferable
import Foundation
import UniformTypeIdentifiers

// MARK: - Person

struct PersonEntity: IndexedEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Person", numericFormat: "\(placeholder: .int) people")
    static let defaultQuery = PersonQuery()

    var id: UUID
    var name: String
    var subtitle: String
    var thumbnail: Data?

    @Property(title: "Phone")
    var phone: String?

    @Property(title: "Email")
    var email: String?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: subtitle.isEmpty ? nil : "\(subtitle)",
            image: thumbnail.map { .init(data: $0) } ?? .init(systemName: "person.crop.circle.fill"))
    }

    init(id: UUID, name: String, subtitle: String, thumbnail: Data?, phone: String?, email: String?) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.thumbnail = thumbnail
        self.phone = phone
        self.email = email
    }

    @MainActor
    init(_ p: Person) {
        self.init(id: p.uuid, name: p.displayName, subtitle: p.subtitle, thumbnail: p.thumbnailData,
                  phone: p.phoneList.first?.value, email: p.emailList.first?.value)
        keywords = p.groupList.map(\.displayName) + [p.organization ?? "", p.jobTitle ?? "", p.city ?? "", p.metEvent ?? ""].filter { !$0.isEmpty }
    }

    var keywords: [String] = []

    /// Spotlight semantic-index attributes (iOS 18 IndexedEntity).
    var attributeSet: CSSearchableItemAttributeSet {
        let a = CSSearchableItemAttributeSet(contentType: .contact)
        a.displayName = name
        a.contentDescription = subtitle
        a.keywords = keywords
        a.thumbnailData = thumbnail
        if let phone { a.phoneNumbers = [phone] }
        if let email { a.emailAddresses = [email] }
        return a
    }

    /// Re-indexes specific people right after they change (full reindex happens on background).
    @MainActor
    static func index(_ people: [Person]) {
        let entities = people.map(PersonEntity.init)
        Task { try? await CSSearchableIndex.default().indexAppEntities(entities) }
    }
}

extension PersonEntity: Transferable {
    /// Lets Shortcuts pass a person to other apps as a vCard (or plain name).
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .vCard) { entity in
            try await entity.vCardData()
        }
        ProxyRepresentation(exporting: \.name)
    }

    func vCardData() async throws -> Data {
        let id = self.id
        let card: String? = await MainActor.run {
            guard let p = DataStore.person(id: id, in: PersistenceController.shared.viewContext) else { return nil }
            return VCardCodec.encode(p.snapshot(), photoJPEG: p.thumbnailData)
        }
        guard let card, let data = card.data(using: .utf8) else { throw IntentError.personNotFound }
        return data
    }
}

struct PersonQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [PersonEntity] {
        let ctx = PersistenceController.shared.viewContext
        return identifiers.compactMap { DataStore.person(id: $0, in: ctx) }.map(PersonEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [PersonEntity] {
        let ctx = PersistenceController.shared.viewContext
        let docs = DataStore.allPeople(in: ctx).map(SearchDocument.init)
        return SearchEngine.search(SearchQuery.parse(string), in: docs).prefix(20).map { PersonEntity($0.person) }
    }

    @MainActor
    func suggestedEntities() async throws -> [PersonEntity] {
        let ctx = PersistenceController.shared.viewContext
        let people = DataStore.allPeople(in: ctx)
        let favorites = people.filter(\.isFavorite)
        let recent = people.filter { $0.lastViewedAt != nil }.sorted { ($0.lastViewedAt ?? .distantPast) > ($1.lastViewedAt ?? .distantPast) }
        var seen = Set<UUID>()
        return (favorites + recent + people).filter { seen.insert($0.uuid).inserted }.prefix(20).map(PersonEntity.init)
    }
}

// MARK: - Group

struct GroupEntity: AppEntity, Identifiable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Group")
    static let defaultQuery = GroupQuery()

    var id: UUID
    var name: String
    var symbol: String
    var count: Int

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(count) people", image: .init(systemName: symbol))
    }

    @MainActor
    init(_ g: ContactGroup) {
        id = g.id ?? UUID()
        name = g.displayName
        symbol = g.symbolName?.isEmpty == false ? g.symbolName! : "person.3.fill"
        count = g.memberCount
    }
}

struct GroupQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [GroupEntity] {
        let ctx = PersistenceController.shared.viewContext
        return identifiers.compactMap { DataStore.group(id: $0, in: ctx) }.map(GroupEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [GroupEntity] {
        let needle = string.folded
        return assignableGroups().filter { needle.isEmpty || $0.displayName.folded.contains(needle) }.map(GroupEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [GroupEntity] {
        assignableGroups().map(GroupEntity.init)
    }

    /// Smart groups are rule-driven, so people can't be added to them by hand.
    @MainActor
    private func assignableGroups() -> [ContactGroup] {
        DataStore.groups(in: PersistenceController.shared.viewContext).filter { $0.kind != .smart }
    }
}

// MARK: - Interaction kind

enum InteractionKindAppEnum: String, AppEnum {
    case call, message, email, meeting, introduction, note, gift

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Interaction")
    static let caseDisplayRepresentations: [InteractionKindAppEnum: DisplayRepresentation] = [
        .call: DisplayRepresentation(title: "Call", image: .init(systemName: "phone.fill")),
        .message: DisplayRepresentation(title: "Message", image: .init(systemName: "message.fill")),
        .email: DisplayRepresentation(title: "Email", image: .init(systemName: "envelope.fill")),
        .meeting: DisplayRepresentation(title: "Met up", image: .init(systemName: "person.2.fill")),
        .introduction: DisplayRepresentation(title: "Introduction", image: .init(systemName: "point.3.connected.trianglepath.dotted")),
        .note: DisplayRepresentation(title: "Note", image: .init(systemName: "note.text")),
        .gift: DisplayRepresentation(title: "Gift", image: .init(systemName: "gift.fill")),
    ]

    var kind: InteractionKind { InteractionKind(rawValue: rawValue) ?? .note }
}

enum IntentError: Error, CustomLocalizedStringResourceConvertible {
    case personNotFound
    case groupNotFound
    case missingName

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .personNotFound: "That person couldn't be found in Contax."
        case .groupNotFound: "That group couldn't be found in Contax."
        case .missingName: "Please give the person a name, phone number or email."
        }
    }
}
