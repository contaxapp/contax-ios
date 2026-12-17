import CoreData
import PhotosUI
import SwiftUI
#if canImport(ImagePlayground)
import ImagePlayground
#endif

struct GroupEditorView: View {
    let group: ContactGroup?
    let kind: GroupKind
    let prefillMembers: [Person]

    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @State private var name: String
    @State private var details: String
    @State private var symbol: String
    @State private var colorName: String
    @State private var imageData: Data?
    @State private var reconnectDays: Int
    @State private var eventDate: Date
    @State private var ruleSet: SmartRuleSet
    @State private var selected: Set<NSManagedObjectID>
    @State private var photoItem: PhotosPickerItem?
    @State private var showPlayground = false
    @State private var showMemberPicker = false
    @State private var confirmDiscard = false

    static let symbols = [
        "person.3.fill", "person.2.fill", "heart.fill", "star.fill", "house.fill", "briefcase.fill",
        "building.2.fill", "building.columns.fill", "graduationcap.fill", "book.fill", "laptopcomputer", "hammer.fill",
        "airplane", "car.fill", "tram.fill", "globe.americas.fill", "map.fill", "mappin.circle.fill",
        "ticket.fill", "music.note", "guitars.fill", "gamecontroller.fill", "sportscourt.fill", "figure.run",
        "figure.climbing", "bicycle", "dumbbell.fill", "soccerball", "fork.knife", "cup.and.saucer.fill",
        "wineglass.fill", "birthday.cake.fill", "gift.fill", "camera.fill", "paintpalette.fill", "leaf.fill",
        "pawprint.fill", "cross.case.fill", "banknote.fill", "chart.line.uptrend.xyaxis", "lightbulb.fill", "sparkles",
    ]

    init(group: ContactGroup?, kind: GroupKind, prefillMembers: [Person]) {
        self.group = group
        self.kind = group?.kind ?? kind
        self.prefillMembers = prefillMembers
        let k = group?.kind ?? kind
        _name = State(initialValue: group?.name ?? "")
        _details = State(initialValue: group?.details ?? "")
        _symbol = State(initialValue: group?.symbolName ?? {
            switch k {
            case .event: "ticket.fill"
            case .smart: "wand.and.stars"
            default: "person.3.fill"
            }
        }())
        _colorName = State(initialValue: group?.colorName ?? (k == .event ? "purple" : k == .smart ? "indigo" : "teal"))
        _imageData = State(initialValue: group?.imageData)
        _reconnectDays = State(initialValue: Int(group?.reconnectDays ?? 0))
        _eventDate = State(initialValue: group?.eventDate ?? .now)
        _ruleSet = State(initialValue: group.map { SmartRuleSet.decode($0.smartRules) } ?? SmartRuleSet(matchAll: true, rules: [SmartRule()]))
        _selected = State(initialValue: Set(prefillMembers.map(\.objectID)).union(group?.memberList.map(\.objectID) ?? []))
    }

    private var isNew: Bool { group == nil }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var editsMembers: Bool { kind == .custom || kind == .event }

    private var isDirty: Bool {
        guard let group else { return !trimmedName.isEmpty || !details.isEmpty || !selected.isEmpty }
        return trimmedName != (group.name ?? "") || details != (group.details ?? "") || symbol != group.symbolName
            || colorName != group.colorName || imageData != group.imageData || reconnectDays != Int(group.reconnectDays)
            || (kind == .smart && ruleSet != SmartRuleSet.decode(group.smartRules))
            || (editsMembers && selected != Set(group.memberList.map(\.objectID)))
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    GroupIconPreview(symbol: symbol, colorName: colorName, imageData: imageData, size: 84)
                    TextField(kind == .event ? "Event name" : "Group name", text: $name)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .submitLabel(.done)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .listRowBackground(Color.clear)
            }

            Section {
                TextField("What brings these people together?", text: $details, axis: .vertical)
                    .lineLimit(2...5)
            } header: {
                Text("Description")
            } footer: {
                Text("A little context helps when you come back to this group months from now.")
            }

            if kind == .event {
                Section("Event") {
                    DatePicker("Date", selection: $eventDate, displayedComponents: .date)
                }
            }

            if kind == .accessLevel {
                Section {
                    Picker("Check in", selection: $reconnectDays) {
                        ForEach(GroupCadence.options, id: \.self) { Text(GroupCadence.label($0)).tag($0) }
                    }
                } header: {
                    Text("Reconnect cadence")
                } footer: {
                    Text("Contax nudges you on For You when it's been longer than this since you were in touch with someone in this circle.")
                }
            }

            if kind == .smart {
                SmartRulesEditor(ruleSet: $ruleSet, people: Array(people))
            }

            if editsMembers {
                membersSection
            }

            Section("Icon") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 10)], spacing: 10) {
                    ForEach(Self.symbols, id: \.self) { s in
                        Button {
                            symbol = s
                        } label: {
                            Image(systemName: s)
                                .font(.system(size: 18, weight: .semibold))
                                .frame(width: 44, height: 44)
                                .foregroundStyle(symbol == s ? Color.white : Palette.color(colorName))
                                .background(symbol == s ? AnyShapeStyle(Palette.color(colorName)) : AnyShapeStyle(Palette.color(colorName).opacity(0.12)),
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(s.replacingOccurrences(of: ".", with: " "))
                        .accessibilityAddTraits(symbol == s ? .isSelected : [])
                    }
                }
                .padding(.vertical, 4)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(Palette.names, id: \.self) { c in
                            Button {
                                colorName = c
                            } label: {
                                Circle()
                                    .fill(Palette.color(c).gradient)
                                    .frame(width: 30, height: 30)
                                    .overlay {
                                        if colorName == c {
                                            Circle().stroke(Color.primary, lineWidth: 2).padding(-4)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(c)
                            .accessibilityAddTraits(colorName == c ? .isSelected : [])
                        }
                    }
                    .padding(6)
                }
            }

            Section {
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label(imageData == nil ? "Choose Photo" : "Change Photo", systemImage: "photo.on.rectangle")
                }
                #if canImport(ImagePlayground)
                if #available(iOS 18.1, *) {
                    PlaygroundButton { showPlayground = true }
                }
                #endif
                if imageData != nil {
                    Button("Remove Photo", systemImage: "trash", role: .destructive) { imageData = nil }
                }
            } header: {
                Text("Cover photo")
            } footer: {
                Text("Optional. Image Playground can create one on device from the group's name.")
            }
        }
        .navigationTitle(isNew ? "New \(kind.title)" : "Edit \(kind.title)")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(isDirty)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { if isDirty { confirmDiscard = true } else { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isNew ? "Create" : "Save") { save() }
                    .fontWeight(.semibold)
                    .disabled(trimmedName.isEmpty || (kind == .smart && ruleSet.rules.allSatisfy { $0.value.isEmpty && !$0.field.isBoolean }))
            }
        }
        .confirmationDialog("Discard changes?", isPresented: $confirmDiscard) {
            Button("Discard Changes", role: .destructive) { dismiss() }
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let ui = UIImage(data: data) {
                    imageData = ImageTools.normalized(ui, maxSide: 800)
                }
            }
        }
        .modifier(PlaygroundSheet(isPresented: $showPlayground, concept: trimmedName.isEmpty ? (details.isEmpty ? "friends" : details) : trimmedName) { data in
            imageData = data
        })
        .sheet(isPresented: $showMemberPicker) {
            GroupMemberPicker(title: "Choose People", selection: selected) { selected = $0 }
        }
    }

    private var membersSection: some View {
        let chosen = people.filter { selected.contains($0.objectID) }
        return Section {
            Button {
                showMemberPicker = true
            } label: {
                HStack {
                    Label(chosen.isEmpty ? "Add People" : "\(chosen.count) \(chosen.count == 1 ? "person" : "people")", systemImage: "person.badge.plus")
                    Spacer()
                    AvatarStack(people: Array(chosen.prefix(5)), size: 26, max: 4)
                }
            }
        } header: {
            Text("People")
        }
    }

    private func save() {
        let g = group ?? ContactGroup(context: ctx)
        if group == nil {
            g.kind = kind
            let maxOrder = DataStore.groups(in: ctx).map(\.sortOrder).max() ?? 0
            g.sortOrder = maxOrder < Int16.max ? maxOrder + 1 : maxOrder
        }
        g.name = trimmedName
        g.details = details.trimmingCharacters(in: .whitespacesAndNewlines)
        g.symbolName = symbol
        g.colorName = colorName
        g.imageData = imageData
        switch kind {
        case .accessLevel:
            g.reconnectDays = Int16(reconnectDays)
        case .smart:
            g.smartRules = SmartRuleSet(matchAll: ruleSet.matchAll, rules: ruleSet.rules.filter { !$0.value.isEmpty || $0.field.isBoolean }).encoded
        case .event:
            g.eventDate = eventDate
        case .custom:
            break
        }
        if editsMembers {
            for p in g.memberList where !selected.contains(p.objectID) { g.removeFromMembers(p) }
            let current = Set(g.memberList.map(\.objectID))
            for id in selected where !current.contains(id) {
                if let p = try? ctx.existingObject(with: id) as? Person { g.addToMembers(p) }
            }
        }
        ctx.saveIfNeeded()
        if kind == .smart { SmartGroupEngine.refreshAll(in: ctx, force: true) }
        if isNew { router.show(toast: "Created \(trimmedName)") }
        dismiss()
    }
}

// MARK: - Icon preview

struct GroupIconPreview: View {
    let symbol: String
    let colorName: String
    let imageData: Data?
    var size: CGFloat = 84

    var body: some View {
        ZStack {
            if let imageData, let ui = UIImage(data: imageData) {
                Image(uiImage: ui).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [Palette.color(colorName), Palette.color(colorName).opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: symbol)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .shadow(color: Palette.color(colorName).opacity(0.3), radius: 12, y: 5)
        .accessibilityHidden(true)
    }
}

// MARK: - Image Playground (iOS 18.1+, on-device replacement for stock group photos)

#if canImport(ImagePlayground)
@available(iOS 18.1, *)
private struct PlaygroundButton: View {
    @Environment(\.supportsImagePlayground) private var supported
    let action: () -> Void
    var body: some View {
        if supported {
            Button("Create with Image Playground", systemImage: "apple.image.playground", action: action)
        }
    }
}
#endif

private struct PlaygroundSheet: ViewModifier {
    @Binding var isPresented: Bool
    let concept: String
    let onImage: (Data) -> Void

    func body(content: Content) -> some View {
        #if canImport(ImagePlayground)
        if #available(iOS 18.1, *) {
            content.imagePlaygroundSheet(isPresented: $isPresented, concept: concept) { url in
                if let data = try? Data(contentsOf: url) {
                    if let ui = UIImage(data: data), let normalized = ImageTools.normalized(ui, maxSide: 800) {
                        onImage(normalized)
                    } else {
                        onImage(data)
                    }
                }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}
