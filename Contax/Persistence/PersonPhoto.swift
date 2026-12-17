import CoreData
import Foundation

/// "Photos together" — moments with a person (Notion: View → Photos together). Images are stored as
/// downscaled JPEGs (CloudKit assets); `assetIdentifier` remembers the Photos library item on this device.
@objc(PersonPhoto)
public final class PersonPhoto: NSManagedObject, Identifiable {
    @NSManaged public var id: UUID?
    @NSManaged public var imageData: Data?
    @NSManaged public var thumbnailData: Data?
    @NSManaged public var caption: String?
    @NSManaged public var takenAt: Date?
    @NSManaged public var place: String?
    @NSManaged public var assetIdentifier: String?
    @NSManaged public var createdAt: Date?
    @NSManaged public var person: Person?

    public override func awakeFromInsert() {
        super.awakeFromInsert()
        if id == nil { id = UUID() }
        if createdAt == nil { createdAt = .now }
    }
}

extension Person {
    /// Newest first (by when the photo was taken, falling back to when it was added).
    var photoList: [PersonPhoto] {
        (photos as? Set<PersonPhoto> ?? []).sorted { ($0.takenAt ?? $0.createdAt ?? .distantPast) > ($1.takenAt ?? $1.createdAt ?? .distantPast) }
    }
}

extension DataStore {
    @discardableResult
    static func addPhoto(_ data: Data, to person: Person, takenAt: Date? = nil, place: String = "", assetIdentifier: String = "") -> PersonPhoto? {
        guard let ctx = person.managedObjectContext, let image = PlatformImage(data: data) else { return nil }
        let photo = PersonPhoto(context: ctx)
        photo.imageData = ImageTools.normalized(image, maxSide: 1600)
        photo.thumbnailData = ImageTools.thumbnail(from: image, side: 360)
        photo.takenAt = takenAt
        photo.place = place
        photo.assetIdentifier = assetIdentifier
        photo.person = person
        person.modifiedAt = .now
        return photo
    }
}
