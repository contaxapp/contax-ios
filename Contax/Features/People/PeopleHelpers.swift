import CoreData
import CoreTransferable
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Label options

enum LabelOptions {
    static let phone = ["mobile", "iphone", "home", "work", "main", "other"]
    static let email = ["home", "work", "icloud", "school", "other"]
    static let address = ["home", "work", "other"]
    static let date = ["anniversary", "other"]
    static let social = ["linkedin", "twitter", "instagram", "facebook", "github", "website", "other"]

    static func socialSymbol(_ service: String) -> String {
        switch service.lowercased() {
        case "linkedin": "briefcase.fill"
        case "twitter", "x": "bubble.left.fill"
        case "instagram": "camera.fill"
        case "facebook": "person.2.fill"
        case "github": "chevron.left.forwardslash.chevron.right"
        case "website": "globe"
        default: "at"
        }
    }

    static func socialTitle(_ service: String) -> String {
        switch service.lowercased() {
        case "linkedin": "LinkedIn"
        case "twitter": "X / Twitter"
        case "github": "GitHub"
        default: service.capitalized
        }
    }
}

/// Menu that picks a label from a list (with a custom option).
struct LabelMenu: View {
    @Binding var label: String
    let options: [String]
    @State private var customizing = false
    @State private var custom = ""

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { o in
                Button { label = o } label: {
                    if o == label { Label(o.capitalized, systemImage: "checkmark") } else { Text(o.capitalized) }
                }
            }
            Divider()
            Button("Custom…") { custom = ""; customizing = true }
        } label: {
            HStack(spacing: 3) {
                Text(label.isEmpty ? "label" : label.capitalized).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .font(.subheadline)
            .frame(width: 92, alignment: .leading)
        }
        .alert("Custom label", isPresented: $customizing) {
            TextField("Label", text: $custom)
            Button("Done") { if !custom.isEmpty { label = custom.lowercased() } }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Camera

struct CameraPicker: UIViewControllerRepresentable {
    var onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let vc = UIImagePickerController()
        vc.sourceType = Self.isAvailable ? .camera : .photoLibrary
        vc.cameraDevice = .front
        vc.allowsEditing = true
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = (info[.editedImage] ?? info[.originalImage]) as? UIImage { parent.onImage(img) }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

// MARK: - Activity sheet

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Transferable vCard

struct VCardTransfer: Transferable {
    let text: String
    let name: String

    init(person: Person) {
        name = person.displayName
        text = VCardCodec.encode(person.snapshot(includeNotes: false), photoJPEG: person.thumbnailData)
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .vCard) { Data($0.text.utf8) }
            .suggestedFileName { $0.name + ".vcf" }
    }
}

// MARK: - Actions

@MainActor
enum PeopleActions {
    /// Deletes people and (if enabled) their linked Apple Contacts records.
    static func delete(_ people: [Person], in ctx: NSManagedObjectContext) {
        let prefs = Preferences.shared
        let ids = people.map(\.uuid)
        if prefs.writeBackToContacts && prefs.propagateDeletes {
            AppleContactsSync.shared.deleteLinked(ids)
        }
        DataStore.delete(people, in: ctx)
        ctx.saveIfNeeded()
    }

    static func toggleFavorite(_ p: Person) {
        p.isFavorite.toggle()
        p.modifiedAt = .now
        p.managedObjectContext?.saveIfNeeded()
    }

    static func message(_ p: Person) {
        guard let number = p.phoneList.first?.value else { return }
        Communicator.openMessages(number)
        DataStore.logInteraction(.message, with: p, summary: "Messaged")
        p.managedObjectContext?.saveIfNeeded()
    }

    /// Finds a custom/event group by name, creating a custom group if missing.
    static func group(named name: String, in ctx: NSManagedObjectContext) -> ContactGroup {
        let target = name.folded
        if let g = DataStore.groups(in: ctx).first(where: { $0.kind != .accessLevel && $0.kind != .smart && $0.displayName.folded == target }) {
            return g
        }
        let g = ContactGroup(context: ctx)
        g.name = name.trimmingCharacters(in: .whitespaces).capitalizedFirst
        g.kind = .custom
        g.colorName = Palette.names.randomElement()
        return g
    }

    /// Records where a new person was met (async; optional location permission).
    static func captureCreationPlace(for person: Person) {
        Task { @MainActor in
            guard let (loc, name) = await LocationService.shared.currentPlace() else { return }
            guard !person.isDeleted else { return }
            person.createdLatitude = loc.coordinate.latitude
            person.createdLongitude = loc.coordinate.longitude
            person.createdPlace = name
            if (person.metAt ?? "").isEmpty, !name.isEmpty { person.metAt = name }
            person.managedObjectContext?.saveIfNeeded()
        }
    }

    static func resolveTimeZone(for person: Person, geocode: Bool) {
        if (person.timeZoneID ?? "").isEmpty {
            let tz = TimeZoneResolver.timeZoneID(for: person)
            if !tz.isEmpty { person.timeZoneID = tz }
        }
        guard geocode else { return }
        let city = person.city ?? "", country = person.country ?? ""
        guard !city.isEmpty || !country.isEmpty else { return }
        Task { @MainActor in
            let (tz, cc) = await TimeZoneResolver.geocode(city: city, country: country)
            guard !person.isDeleted else { return }
            if let tz { person.timeZoneID = tz.identifier }
            if let cc { person.countryCode = cc }
            person.managedObjectContext?.saveIfNeeded()
        }
    }
}

// MARK: - Person picker

struct PersonPickerList: View {
    let excluding: Set<NSManagedObjectID>
    let onPick: (Person) -> Void

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)],
                  predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>
    @State private var query = ""

    var filtered: [Person] {
        let q = query.folded
        return people.filter { !excluding.contains($0.objectID) }
            .filter { q.isEmpty || $0.displayName.folded.contains(q) || ($0.organization ?? "").folded.contains(q) }
            .sorted { $0.sortKey < $1.sortKey }
    }

    var body: some View {
        List(filtered) { p in
            Button { onPick(p) } label: { PersonRow(person: p) }
                .buttonStyle(.plain)
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search people")
        .overlay {
            if filtered.isEmpty { ContentUnavailableView.search(text: query) }
        }
    }
}

extension Date {
    var relativeDayString: String {
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: .now), to: Calendar.current.startOfDay(for: self)).day ?? 0
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        case 2...30: return "in \(days) days"
        default: return formatted(.dateTime.month(.abbreviated).day())
        }
    }
}
