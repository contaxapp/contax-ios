import Foundation

/// Per-device mapping between Contax people (synced via CloudKit, stable UUIDs) and the
/// device's Apple Contacts records (CNContact identifiers are different on every device).
/// Never synced — each device keeps its own links.
final class ContactLinkStore: @unchecked Sendable {
    static let shared = ContactLinkStore()

    struct Link: Codable, Equatable {
        var cnIdentifier: String
        /// Hash of the Apple Contacts record when we last reconciled (always the re-read, never an expectation).
        var cnHash: String
        /// Hash of the Contax person when we last reconciled. While a write is pending this stays at the
        /// pre-edit value so every later pass still sees Contax as changed.
        var contaxHash: String
        /// The synced fields both sides last agreed on; the base of the field-level merge.
        var agreed: PersonSnapshot?
        /// Photo / note fingerprints of each side when they last agreed.
        var contaxPhotoSig: String?
        var applePhotoSig: String?
        var contaxNoteSig: String?
        var appleNoteSig: String?
        /// A Contax edit that hasn't reached Apple Contacts yet. Apple never overwrites it.
        var pendingContax: Bool
        var failedAttempts: Int
        /// Human-readable reason the last write didn't stick.
        var lastError: String?
        /// Contax hash of the content the failed attempts tried to write (a new edit resets the count).
        var attemptedContaxHash: String?
        var nextRetryAt: Date?

        init(cnIdentifier: String, cnHash: String, contaxHash: String, agreed: PersonSnapshot? = nil,
             contaxPhotoSig: String? = nil, applePhotoSig: String? = nil, contaxNoteSig: String? = nil, appleNoteSig: String? = nil,
             pendingContax: Bool = false, failedAttempts: Int = 0, lastError: String? = nil,
             attemptedContaxHash: String? = nil, nextRetryAt: Date? = nil) {
            self.cnIdentifier = cnIdentifier
            self.cnHash = cnHash
            self.contaxHash = contaxHash
            self.agreed = agreed
            self.contaxPhotoSig = contaxPhotoSig
            self.applePhotoSig = applePhotoSig
            self.contaxNoteSig = contaxNoteSig
            self.appleNoteSig = appleNoteSig
            self.pendingContax = pendingContax
            self.failedAttempts = failedAttempts
            self.lastError = lastError
            self.attemptedContaxHash = attemptedContaxHash
            self.nextRetryAt = nextRetryAt
        }

        enum CodingKeys: String, CodingKey {
            case cnIdentifier, cnHash, contaxHash, agreed, contaxPhotoSig, applePhotoSig, contaxNoteSig, appleNoteSig
            case pendingContax, failedAttempts, lastError, attemptedContaxHash, nextRetryAt
        }

        /// Older link files only have the three hashes; everything newer is optional, and a snapshot
        /// that no longer decodes (schema change) just drops back to hash-only reconciliation.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            cnIdentifier = try c.decode(String.self, forKey: .cnIdentifier)
            cnHash = try c.decode(String.self, forKey: .cnHash)
            contaxHash = try c.decode(String.self, forKey: .contaxHash)
            agreed = (try? c.decodeIfPresent(PersonSnapshot.self, forKey: .agreed)) ?? nil
            contaxPhotoSig = (try? c.decodeIfPresent(String.self, forKey: .contaxPhotoSig)) ?? nil
            applePhotoSig = (try? c.decodeIfPresent(String.self, forKey: .applePhotoSig)) ?? nil
            contaxNoteSig = (try? c.decodeIfPresent(String.self, forKey: .contaxNoteSig)) ?? nil
            appleNoteSig = (try? c.decodeIfPresent(String.self, forKey: .appleNoteSig)) ?? nil
            pendingContax = (try? c.decodeIfPresent(Bool.self, forKey: .pendingContax)) ?? false
            failedAttempts = (try? c.decodeIfPresent(Int.self, forKey: .failedAttempts)) ?? 0
            lastError = (try? c.decodeIfPresent(String.self, forKey: .lastError)) ?? nil
            attemptedContaxHash = (try? c.decodeIfPresent(String.self, forKey: .attemptedContaxHash)) ?? nil
            nextRetryAt = (try? c.decodeIfPresent(Date.self, forKey: .nextRetryAt)) ?? nil
        }
    }

    private let queue = DispatchQueue(label: "contax.links")
    private var links: [UUID: Link] = [:]
    private let url: URL

    /// Where the links live (tests use their own file).
    let fileURL: URL

    init(filename: String = "contact-links.json") {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Contax", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent(filename)
        fileURL = url
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode([UUID: Link].self, from: data) {
            links = decoded
        }
    }

    var all: [UUID: Link] { queue.sync { links } }

    func link(for personID: UUID) -> Link? { queue.sync { links[personID] } }

    func personID(forCN identifier: String) -> UUID? {
        queue.sync { links.first { $0.value.cnIdentifier == identifier }?.key }
    }

    func set(_ link: Link, for personID: UUID) {
        queue.sync { links[personID] = link }
    }

    /// Applies a change to one link atomically.
    func update(_ personID: UUID, _ change: (inout Link) -> Void) {
        queue.sync {
            guard var l = links[personID] else { return }
            change(&l)
            links[personID] = l
        }
    }

    func remove(_ personID: UUID) {
        queue.sync { _ = links.removeValue(forKey: personID) }
    }

    func transferLinks(from old: UUID, to new: UUID) {
        queue.sync {
            guard let l = links.removeValue(forKey: old) else { return }
            if links[new] == nil { links[new] = l }
        }
        persist()
    }

    func reset() {
        queue.sync { links = [:] }
        persist()
    }

    func persist() {
        let snapshot = all
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
