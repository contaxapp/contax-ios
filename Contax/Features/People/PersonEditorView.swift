import CoreData
import PhotosUI
import SwiftUI

/// Create / edit a person. Used inside a NavigationStack sheet.
struct PersonEditorView: View {
    let person: Person?
    let prefill: PersonSnapshot?

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @Environment(Preferences.self) private var prefs

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "accessRank", ascending: true)],
                  predicate: NSPredicate(format: "kindRaw == 1"))
    private var circles: FetchedResults<ContactGroup>

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "name", ascending: true)],
                  predicate: NSPredicate(format: "kindRaw == 0 OR kindRaw == 3"))
    private var groups: FetchedResults<ContactGroup>

    // Editable state
    struct EditLabeled: Identifiable, Equatable { var id = UUID(); var label: String; var value: String }
    struct EditAddress: Identifiable, Equatable { var id = UUID(); var value: PersonSnapshot.Address }
    struct EditSocial: Identifiable, Equatable { var id = UUID(); var value: PersonSnapshot.Social }
    struct EditDate: Identifiable, Equatable { var id = UUID(); var value: PersonSnapshot.DayMonth }

    @State private var base: PersonSnapshot
    @State private var phones: [EditLabeled]
    @State private var emails: [EditLabeled]
    @State private var addresses: [EditAddress]
    @State private var socials: [EditSocial]
    @State private var dates: [EditDate]
    @State private var hasBirthday: Bool
    @State private var birthday: PersonSnapshot.DayMonth
    @State private var metDate: Date?
    @State private var circleID: NSManagedObjectID?
    @State private var groupIDs: Set<NSManagedObjectID>
    @State private var reconnectDays: Int
    @State private var expires: Date?
    @State private var isAnonymous: Bool
    @State private var firstNote: String
    @State private var photoData: Data?
    @State private var thumbnailData: Data?
    @State private var photoChanged = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showCamera = false
    @State private var confirmDiscard = false
    @State private var original: PersonSnapshot
    @State private var prefillGroupNames: [String]
    @State private var addedDate: Date
    @State private var archived: Bool
    struct EditFact: Identifiable, Equatable { var id = UUID(); var objectID: NSManagedObjectID?; var category: FactCategory; var label: String; var value: String }
    struct NewLink: Identifiable { let id = UUID(); let other: Person?; let name: String; let kind: RelationshipKind }
    @State private var facts: [EditFact]
    @State private var originalFacts: [EditFact]
    @State private var removedRelationships: Set<NSManagedObjectID> = []
    @State private var newLinks: [NewLink] = []
    @State private var addingLink = false
    @State private var saveTick = 0
    @State private var addedChanged = false

    init(person: Person?, prefill: PersonSnapshot?) {
        self.person = person
        self.prefill = prefill
        var snap = person?.snapshot(includeNotes: false) ?? prefill ?? PersonSnapshot()
        let note = person == nil ? (prefill?.notes.joined(separator: "\n") ?? "") : ""
        let groupNames = person == nil ? (prefill?.groups ?? []) : []
        snap.notes = []
        snap.groups = []
        _base = State(initialValue: snap)
        _original = State(initialValue: snap)
        _phones = State(initialValue: snap.phones.map { EditLabeled(label: $0.label, value: $0.value) })
        _emails = State(initialValue: snap.emails.map { EditLabeled(label: $0.label, value: $0.value) })
        _addresses = State(initialValue: snap.addresses.map { EditAddress(value: $0) })
        _socials = State(initialValue: snap.socials.map { EditSocial(value: $0) })
        _dates = State(initialValue: snap.dates.map { EditDate(value: $0) })
        _hasBirthday = State(initialValue: snap.birthday != nil)
        _birthday = State(initialValue: snap.birthday ?? .init(label: "birthday", day: 1, month: 1))
        _metDate = State(initialValue: person?.metDate)
        _circleID = State(initialValue: person?.accessLevel?.objectID)
        _groupIDs = State(initialValue: Set(person?.customGroups.filter { $0.kind != .smart }.map(\.objectID) ?? []))
        _reconnectDays = State(initialValue: Int(person?.reconnectDays ?? 0))
        _expires = State(initialValue: person?.expiresAt)
        _isAnonymous = State(initialValue: person?.isAnonymous ?? false)
        _firstNote = State(initialValue: note)
        _photoData = State(initialValue: person?.photoData)
        _thumbnailData = State(initialValue: person?.thumbnailData)
        _prefillGroupNames = State(initialValue: groupNames)
        _addedDate = State(initialValue: person?.createdAt ?? .now)
        _archived = State(initialValue: person?.isArchived ?? false)
        let f = person?.factList.map { EditFact(objectID: $0.objectID, category: $0.factCategory, label: $0.label ?? "", value: $0.value ?? "") } ?? []
        _facts = State(initialValue: f)
        _originalFacts = State(initialValue: f)
    }

    private var isNew: Bool { person == nil }

    private var current: PersonSnapshot {
        var s = base
        s.phones = phones.map { .init(label: $0.label, value: $0.value.trimmingCharacters(in: .whitespaces)) }.filter { !$0.value.isEmpty }
        s.emails = emails.map { .init(label: $0.label, value: $0.value.trimmingCharacters(in: .whitespaces)) }.filter { !$0.value.isEmpty }
        s.addresses = addresses.map(\.value).filter { !$0.singleLine.isEmpty }
        s.socials = socials.map(\.value).filter { !($0.url.isEmpty && $0.username.isEmpty) }
        s.dates = dates.map(\.value)
        s.birthday = hasBirthday ? birthday : nil
        return s
    }

    private var isDirty: Bool {
        current != original || photoChanged || !firstNote.isEmpty && isNew
            || circleID != person?.accessLevel?.objectID
            || groupIDs != Set(person?.customGroups.filter { $0.kind != .smart }.map(\.objectID) ?? [])
            || reconnectDays != Int(person?.reconnectDays ?? 0) || expires != person?.expiresAt
            || metDate != person?.metDate || isAnonymous != (person?.isAnonymous ?? false) || addedChanged || archived != (person?.isArchived ?? false) || facts != originalFacts || !removedRelationships.isEmpty || !newLinks.isEmpty
    }

    private var canSave: Bool {
        let s = current
        return !(s.givenName.isEmpty && s.familyName.isEmpty && s.organization.isEmpty && s.nickname.isEmpty && s.phones.isEmpty && s.emails.isEmpty)
    }

    var body: some View {
        Form {
            photoSection
            nameSection
            workSection
            labeledSection(title: "Phone", symbol: "phone", items: $phones, options: LabelOptions.phone, keyboard: .phonePad, contentType: .telephoneNumber, defaultLabel: "mobile")
            labeledSection(title: "Email", symbol: "envelope", items: $emails, options: LabelOptions.email, keyboard: .emailAddress, contentType: .emailAddress, defaultLabel: isNew ? "work" : "home")
            locationSection
            addressSection
            datesSection
            socialSection
            howWeMetSection
            factsSection
            connectionsSection
            relationshipSection
            if isNew { noteSection }
        }
        .navigationTitle(isNew ? "New Person" : "Edit")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .interactiveDismissDisabled(isDirty)
        .sensoryFeedback(.success, trigger: saveTick)
        .sheet(isPresented: $addingLink) {
            AddConnectionSheet(person: person, onPick: { other, name, kind in
                newLinks.append(NewLink(other: other, name: name, kind: kind))
            })
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if isDirty { confirmDiscard = true } else { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isNew ? "Add" : "Save") { save() }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
            }
        }
        .confirmationDialog("Discard changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let ui = UIImage(data: data) { setPhoto(ui) }
            }
        }
        .sheet(isPresented: $showCamera) {
            CameraPicker { setPhoto($0) }.ignoresSafeArea()
        }
        .onAppear {
            guard isNew, !prefillGroupNames.isEmpty else { return }
            let names = Set(prefillGroupNames.map(\.folded))
            for g in groups where names.contains(g.displayName.folded) { groupIDs.insert(g.objectID) }
        }
    }

    // MARK: Sections

    private var photoSection: some View {
        Section {
            HStack {
                Spacer()
                VStack(spacing: 10) {
                    AvatarView(initials: current.initials, seed: current.displayName, imageData: thumbnailData ?? photoData, size: 96)
                    HStack(spacing: 10) {
                        PhotosPicker(selection: $photoItem, matching: .images) {
                            Label("Choose", systemImage: "photo")
                        }
                        if CameraPicker.isAvailable {
                            Button { showCamera = true } label: { Label("Camera", systemImage: "camera") }
                        }
                        if photoData != nil {
                            Button(role: .destructive) {
                                photoData = nil; thumbnailData = nil; photoChanged = true
                            } label: { Label("Remove", systemImage: "trash") }
                        }
                    }
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .buttonStyle(.borderless)
                }
                Spacer()
            }
        }
        .listRowBackground(Color.clear)
    }

    private var nameSection: some View {
        Section("Name") {
            TextField("First name", text: $base.givenName).textContentType(.givenName)
            TextField("Middle name", text: $base.middleName).textContentType(.middleName)
            TextField("Last name", text: $base.familyName).textContentType(.familyName)
            TextField("Nickname — what you call them", text: $base.nickname).textContentType(.nickname)
            TextField("Phonetic first name — how to say it", text: $base.phoneticGivenName)
            TextField("Phonetic last name", text: $base.phoneticFamilyName)
        }
    }

    private var workSection: some View {
        Section("Work") {
            TextField("Company", text: $base.organization).textContentType(.organizationName)
            TextField("Job title", text: $base.jobTitle).textContentType(.jobTitle)
            TextField("Department", text: $base.department)
        }
    }

    private func labeledSection(title: String, symbol: String, items: Binding<[EditLabeled]>, options: [String],
                                keyboard: UIKeyboardType, contentType: UITextContentType, defaultLabel: String) -> some View {
        Section {
            ForEach(items) { $item in
                HStack {
                    LabelMenu(label: $item.label, options: options)
                    Divider()
                    TextField(title, text: $item.value)
                        .keyboardType(keyboard)
                        .textContentType(contentType)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .onDelete { items.wrappedValue.remove(atOffsets: $0) }
            Button {
                withAnimation { items.wrappedValue.append(EditLabeled(label: items.wrappedValue.isEmpty ? defaultLabel : options.first(where: { o in !items.wrappedValue.contains { $0.label == o } }) ?? "other", value: "")) }
            } label: {
                Label("Add \(title.lowercased())", systemImage: "plus.circle.fill")
            }
        } header: {
            Label(title, systemImage: symbol)
        }
    }

    private var locationSection: some View {
        Section {
            TextField("City", text: $base.city).textContentType(.addressCity)
            TextField("Country", text: $base.country).textContentType(.countryName)
        } header: {
            Label("Location", systemImage: "mappin.and.ellipse")
        } footer: {
            Text("A rough location is enough. Contax uses it to show their local time.")
        }
    }

    private var addressSection: some View {
        Section {
            ForEach($addresses) { $a in
                VStack(alignment: .leading, spacing: 6) {
                    LabelMenu(label: $a.value.label, options: LabelOptions.address)
                    TextField("Street", text: $a.value.street).textContentType(.fullStreetAddress)
                    HStack {
                        TextField("City", text: $a.value.city).textContentType(.addressCity)
                        TextField("State", text: $a.value.state).textContentType(.addressState)
                    }
                    HStack {
                        TextField("Postal code", text: $a.value.postalCode).textContentType(.postalCode)
                        TextField("Country", text: $a.value.country).textContentType(.countryName)
                    }
                }
                .padding(.vertical, 4)
            }
            .onDelete { addresses.remove(atOffsets: $0) }
            Button {
                withAnimation { addresses.append(EditAddress(value: .init(label: addresses.isEmpty ? "home" : "work"))) }
            } label: { Label("Add address", systemImage: "plus.circle.fill") }
        } header: {
            Label("Addresses", systemImage: "house")
        }
    }

    private var datesSection: some View {
        Section {
            Toggle("Birthday", isOn: $hasBirthday.animation())
            if hasBirthday {
                DayMonthPicker(value: $birthday, allowYear: true)
            }
            ForEach($dates) { $d in
                VStack(alignment: .leading, spacing: 6) {
                    LabelMenu(label: $d.value.label, options: LabelOptions.date)
                    DayMonthPicker(value: $d.value, allowYear: true)
                }
            }
            .onDelete { dates.remove(atOffsets: $0) }
            Button {
                withAnimation { dates.append(EditDate(value: .init(label: "anniversary", day: 1, month: 1))) }
            } label: { Label("Add date", systemImage: "plus.circle.fill") }
        } header: {
            Label("Important dates", systemImage: "calendar")
        }
    }

    private var socialSection: some View {
        Section {
            ForEach($socials) { $s in
                HStack {
                    LabelMenu(label: $s.value.service, options: LabelOptions.social)
                    Divider()
                    TextField(s.value.service == "website" ? "https://…" : "Profile link or @handle", text: Binding(
                        get: { s.value.url.isEmpty ? s.value.username : s.value.url },
                        set: { newValue in
                            if newValue.contains(".") || newValue.contains("/") {
                                s.value.url = newValue
                                if let u = URL(string: newValue.hasPrefix("http") ? newValue : "https://" + newValue) {
                                    s.value.username = s.value.service == "website" ? "" : (u.pathComponents.filter { $0 != "/" && $0 != "in" }.first ?? "")
                                }
                            } else {
                                s.value.username = newValue.replacingOccurrences(of: "@", with: "")
                                s.value.url = Self.profileURL(service: s.value.service, handle: s.value.username)
                            }
                        }))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
            }
            .onDelete { socials.remove(atOffsets: $0) }
            Button {
                withAnimation { socials.append(EditSocial(value: .init(service: "linkedin", username: "", url: ""))) }
            } label: { Label("Add profile", systemImage: "plus.circle.fill") }
        } header: {
            Label("Social profiles", systemImage: "at")
        }
    }

    static func profileURL(service: String, handle: String) -> String {
        guard !handle.isEmpty else { return "" }
        switch service {
        case "linkedin": return "https://www.linkedin.com/in/\(handle)"
        case "twitter": return "https://x.com/\(handle)"
        case "instagram": return "https://instagram.com/\(handle)"
        case "facebook": return "https://facebook.com/\(handle)"
        case "github": return "https://github.com/\(handle)"
        default: return ""
        }
    }

    private var howWeMetSection: some View {
        Section {
            TextField("Event (e.g. Code Conference)", text: $base.metEvent)
            TextField("Place (e.g. Blue Bottle, Hayes Valley)", text: $base.metAt)
            Toggle("Date we met", isOn: Binding(get: { metDate != nil }, set: { metDate = $0 ? (metDate ?? .now) : nil }).animation())
            if let d = metDate {
                DatePicker("Date", selection: Binding(get: { d }, set: { metDate = $0 }), in: ...Date.now, displayedComponents: .date)
            }
        } header: {
            Label("How you met", systemImage: "sparkles")
        }
    }

    private var relationshipSection: some View {
        Section {
            if prefs.showAccessLevels {
                Picker("Circle", selection: $circleID) {
                    Text("None").tag(NSManagedObjectID?.none)
                    ForEach(circles) { c in Label(c.displayName, systemImage: c.symbol).tag(Optional(c.objectID)) }
                }
            }
            NavigationLink {
                GroupMultiSelect(groups: Array(groups), selection: $groupIDs)
            } label: {
                LabeledContent("Groups", value: groupIDs.isEmpty ? "None" : groups.filter { groupIDs.contains($0.objectID) }.map(\.displayName).joined(separator: ", "))
            }
            Picker("Check in every", selection: $reconnectDays) {
                Text("Circle default").tag(0)
                ForEach([7, 14, 30, 60, 90, 180, 365], id: \.self) { Text(cadenceTitle($0)).tag($0) }
                Text("Never").tag(Int(FamilySignals.noCadence))
            }
            Toggle("Temporary contact", isOn: Binding(get: { expires != nil }, set: { expires = $0 ? (expires ?? Calendar.current.date(byAdding: .month, value: 3, to: .now)) : nil }).animation())
            if let e = expires {
                DatePicker("Archive on", selection: Binding(get: { e }, set: { expires = $0 }), in: Date.now..., displayedComponents: .date)
            }
            if person != nil {
                Toggle("Archived", isOn: $archived)
            }
            Toggle("Anonymous (number only)", isOn: $isAnonymous)
            if let person {
                if person.isAddedDateKnown || addedChanged {
                    DatePicker("Added on", selection: Binding(get: { addedDate }, set: { addedDate = $0; addedChanged = true }),
                               in: ...Date.now, displayedComponents: .date)
                } else {
                    HStack {
                        LabeledContent("Added on", value: "Unknown (before Contax)")
                        Button("Set date") { addedDate = .now; addedChanged = true }
                            .buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            Label("Relationship", systemImage: "heart.text.square")
        } footer: {
            Text("Circles set how often Contax nudges you to reconnect. Temporary contacts — a contractor, a one-off seller — are archived automatically on the date. Archived people are hidden but never deleted.")
        }
    }

    private var factsSection: some View {
        Section {
            ForEach($facts) { $f in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Menu {
                            ForEach(FactCategory.allCases) { c in Button { f.category = c } label: { Label(c.title, systemImage: c.symbol) } }
                        } label: { Label(f.category.title, systemImage: f.category.symbol).font(.caption.weight(.semibold)) }
                        Spacer()
                        Menu {
                            ForEach(f.category.suggestions, id: \.self) { s in Button(s) { f.label = s } }
                        } label: { Text(f.label.isEmpty ? "Label" : f.label).font(.caption) }
                    }
                    TextField("What to remember", text: $f.value, axis: .vertical)
                }
            }
            .onDelete { facts.remove(atOffsets: $0) }
            Button {
                withAnimation { facts.append(EditFact(category: .likes, label: "", value: "")) }
            } label: { Label("Add something to remember", systemImage: "plus.circle.fill") }
        } header: {
            Label("Things to remember", systemImage: "brain.head.profile")
        }
    }

    private var connectionsSection: some View {
        Section {
            if let person {
                ForEach(person.relationshipList.filter { !removedRelationships.contains($0.objectID) }) { r in
                    LabeledContent(r.displayOtherName, value: r.relationshipKind.title)
                }
                .onDelete { idx in
                    let visible = person.relationshipList.filter { !removedRelationships.contains($0.objectID) }
                    for i in idx { removedRelationships.insert(visible[i].objectID) }
                }
            }
            ForEach(newLinks) { l in LabeledContent(l.name, value: l.kind.title) }
                .onDelete { newLinks.remove(atOffsets: $0) }
            Button { addingLink = true } label: { Label("Add connection", systemImage: "plus.circle.fill") }
        } header: {
            Label("Connections", systemImage: "point.3.filled.connected.trianglepath.dotted")
        } footer: {
            Text("Family and work links also appear as related names in Apple Contacts.")
        }
    }

    private func saveFacts(on p: Person) {
        let keep = Set(facts.compactMap(\.objectID))
        for f in p.factList where !keep.contains(f.objectID) { ctx.delete(f) }
        for (i, e) in facts.enumerated() {
            let value = e.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id = e.objectID, let f = try? ctx.existingObject(with: id) as? Fact {
                if value.isEmpty { ctx.delete(f); continue }
                f.category = e.category.rawValue; f.label = e.label; f.value = value; f.sortIndex = Int16(i)
            } else if !value.isEmpty {
                DataStore.addFact(category: e.category, label: e.label, value: value, to: p)
            }
        }
    }

    private var noteSection: some View {
        Section {
            TextField("Anything you want to remember…", text: $firstNote, axis: .vertical)
                .lineLimit(3...8)
        } header: {
            Label("Note", systemImage: "note.text")
        }
    }

    // MARK: Actions

    /// Centres the photo on the face (on-device Vision) before storing it.
    private func setPhoto(_ image: UIImage) {
        photoData = ImageTools.normalized(image)
        thumbnailData = ImageTools.thumbnail(from: image)
        photoChanged = true
        Task {
            let centered = await PhotoIntelligence.faceCentered(image)
            photoData = ImageTools.normalized(centered, maxSide: 900)
            thumbnailData = ImageTools.thumbnail(from: centered)
        }
    }

    private func save() {
        let snap = current
        let p: Person
        var previous: PersonSnapshot?
        let locationChanged = snap.city != original.city || snap.country != original.country
        if let person {
            previous = person.snapshot()
            p = person
            p.apply(snap)
        } else {
            p = DataStore.createPerson(from: snap, in: ctx)
        }
        // Fields `apply` treats as additive are set explicitly so they can be cleared.
        p.city = snap.city
        p.region = snap.region
        p.country = snap.country
        p.metAt = snap.metAt
        p.metEvent = snap.metEvent
        p.metDate = metDate
        p.reconnectDays = Int16(reconnectDays)
        p.expiresAt = expires
        p.isAnonymous = isAnonymous
        p.isArchived = archived
        p.phoneticGivenName = snap.phoneticGivenName
        p.phoneticFamilyName = snap.phoneticFamilyName
        saveFacts(on: p)
        for r in p.relationshipList where removedRelationships.contains(r.objectID) { ConnectionsSection.unlinkWithoutSave(r, in: ctx) }
        for l in newLinks {
            if let other = l.other { DataStore.link(p, to: other, kind: l.kind) }
            else {
                let r = Relationship(context: ctx); r.kind = l.kind.rawValue; r.otherName = l.name; r.person = p
            }
        }
        if addedChanged {
            p.createdAt = addedDate
            p.addedSource = .manual
        }
        // First birthday/anniversary saved: the moment notifications become useful, so ask now.
        if (snap.birthday != nil || !snap.dates.isEmpty), Preferences.shared.dateReminders {
            JustInTime.notificationsIfNeeded()
        }
        if photoChanged {
            p.photoData = photoData
            p.thumbnailData = thumbnailData
        }
        if locationChanged { p.timeZoneID = ""; p.countryCode = "" }

        // Circle
        let level = circleID.flatMap { id in circles.first { $0.objectID == id } }
        if level != p.accessLevel { DataStore.setAccessLevel(level, for: p) }
        // Groups (smart groups are rule-driven and left alone)
        for g in p.groupList where (g.kind == .custom || g.kind == .event) && !groupIDs.contains(g.objectID) { p.removeFromGroups(g) }
        for g in groups where groupIDs.contains(g.objectID) { p.addToGroups(g) }

        if isNew {
            ConferenceMode.shared.tag(p)
            if !firstNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { DataStore.addNote(firstNote, to: p) }
        } else if let previous {
            DataStore.recordRevision(for: p, previous: previous)
        }
        p.modifiedAt = .now
        PeopleActions.resolveTimeZone(for: p, geocode: locationChanged)
        ctx.saveIfNeeded()
        if isNew { PeopleActions.captureCreationPlace(for: p) }
        saveTick += 1
        router.show(toast: isNew ? "Added \(p.displayName) 🎉" : "Saved")
        dismiss()
    }
}

// MARK: - Day / month picker

struct DayMonthPicker: View {
    @Binding var value: PersonSnapshot.DayMonth
    var allowYear = true

    private static let months = Calendar.current.monthSymbols

    var body: some View {
        HStack {
            Picker("Month", selection: $value.month) {
                ForEach(1...12, id: \.self) { Text(Self.months[$0 - 1]).tag($0) }
            }
            .labelsHidden()
            Picker("Day", selection: $value.day) {
                ForEach(1...31, id: \.self) { Text("\($0)").tag($0) }
            }
            .labelsHidden()
            if allowYear {
                Picker("Year", selection: $value.year) {
                    Text("No year").tag(0)
                    ForEach((1900...Calendar.current.component(.year, from: .now)).reversed(), id: \.self) { Text(String($0)).tag($0) }
                }
                .labelsHidden()
            }
        }
        .pickerStyle(.menu)
    }
}

// MARK: - Group multi-select

struct GroupMultiSelect: View {
    let groups: [ContactGroup]
    @Binding var selection: Set<NSManagedObjectID>
    @Environment(\.managedObjectContext) private var ctx
    @State private var newName = ""
    @State private var created: [ContactGroup] = []

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("New group", text: $newName)
                        .onSubmit(create)
                    Button("Create", action: create).disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            Section {
                ForEach(created + groups.filter { g in !created.contains(g) }) { g in
                    Button {
                        if selection.contains(g.objectID) { selection.remove(g.objectID) } else { selection.insert(g.objectID) }
                    } label: {
                        HStack(spacing: 12) {
                            GroupIcon(group: g, size: 30)
                            Text(g.displayName).foregroundStyle(.primary)
                            Spacer()
                            if selection.contains(g.objectID) { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
                        }
                    }
                }
            }
        }
        .navigationTitle("Groups")
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let g = PeopleActions.group(named: name, in: ctx)
        ctx.saveIfNeeded()
        created.insert(g, at: 0)
        selection.insert(g.objectID)
        newName = ""
    }
}
