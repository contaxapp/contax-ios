import CoreLocation
import Photos
import PhotosUI
import SwiftUI

/// "Photos together" — moments with a person (Notion: View → Photos together).
struct PhotosTogetherSection: View {
    @ObservedObject var person: Person
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var viewerIndex: Int?
    @State private var showFindHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Photos together", systemImage: "photo.on.rectangle.angled").font(.headline)
                Spacer()
                Menu {
                    PhotosPicker(selection: $pickerItems, maxSelectionCount: 30, matching: .images, photoLibrary: .shared()) {
                        Label("Add photos", systemImage: "plus")
                    }
                    Button { showFindHelp = true } label: { Label("Find photos of \(person.firstName)", systemImage: "person.crop.square.badge.camera") }
                } label: {
                    Image(systemName: "plus.circle.fill").font(.title3)
                }
                .accessibilityLabel("Add photos together")
            }
            if importing {
                HStack(spacing: 8) { ProgressView(); Text("Adding photos…").foregroundStyle(.secondary) }
            }
            let photos = person.photoList
            if photos.isEmpty && !importing {
                PhotosPicker(selection: $pickerItems, maxSelectionCount: 30, matching: .images, photoLibrary: .shared()) {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.stack").font(.title2).foregroundStyle(.tint)
                        Text("Add photos with \(person.firstName)").font(.subheadline.weight(.medium))
                        Text("Moments you share show up here and in your timeline.").font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(Array(photos.enumerated()), id: \.element.objectID) { i, ph in
                            Button { viewerIndex = i } label: {
                                Group {
                                    if let d = ph.thumbnailData ?? ph.imageData, let ui = UIImage(data: d) {
                                        Image(uiImage: ui).resizable().scaledToFill()
                                    } else { Color(.tertiarySystemFill) }
                                }
                                .frame(width: 96, height: 120)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(ph.caption?.isEmpty == false ? ph.caption! : "Photo \(i + 1)")
                        }
                    }
                }
            }
        }
        .card(padding: 14, radius: 20)
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            importing = true
            Task {
                await PhotosImporter.importItems(items, to: person)
                pickerItems = []
                importing = false
            }
        }
        .fullScreenCover(item: Binding(get: { viewerIndex.map { ViewerIndex(value: $0) } }, set: { viewerIndex = $0?.value })) { idx in
            PhotoViewer(person: person, startIndex: idx.value)
        }
        .sheet(isPresented: $showFindHelp) { FindPhotosHelp(person: person, items: $pickerItems) }
    }

    private struct ViewerIndex: Identifiable { let value: Int; var id: Int { value } }
}

enum PhotosImporter {
    /// Imports picked photos, reading creation date & place from the asset when Photos access allows.
    @MainActor
    static func importItems(_ items: [PhotosPickerItem], to person: Person) async {
        let ids = items.compactMap(\.itemIdentifier)
        var assets: [String: PHAsset] = [:]
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if !ids.isEmpty, status == .authorized || status == .limited {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            fetched.enumerateObjects { a, _, _ in assets[a.localIdentifier] = a }
        }
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let asset = item.itemIdentifier.flatMap { assets[$0] }
            var place = ""
            if let loc = asset?.location, let pm = try? await CLGeocoder().reverseGeocodeLocation(loc).first {
                place = [pm.name, pm.locality].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: ", ")
            }
            DataStore.addPhoto(data, to: person, takenAt: asset?.creationDate, place: place, assetIdentifier: item.itemIdentifier ?? "")
        }
        person.managedObjectContext?.saveIfNeeded()
    }
}

/// Honest helper: PhotoKit can't search by person, so we guide the user to their People album.
struct FindPhotosHelp: View {
    let person: Person
    @Binding var items: [PhotosPickerItem]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Find photos of \(person.firstName)").font(.title2.weight(.bold))
                Text("Apple keeps face recognition private to the Photos app, so Contax can't search your library for \(person.firstName) directly.")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 10) {
                    Label("Tap Choose photos below", systemImage: "1.circle.fill")
                    Label("Open Collections → People & Pets", systemImage: "2.circle.fill")
                    Label("Pick \(person.firstName) and select the moments you share", systemImage: "3.circle.fill")
                }
                .font(.subheadline)
                Spacer()
                PhotosPicker(selection: $items, maxSelectionCount: 30, matching: .images, preferredItemEncoding: .automatic, photoLibrary: .shared()) {
                    Text("Choose photos").frame(maxWidth: .infinity)
                }
                .prominentButtonStyle()
                .controlSize(.large)
                .onChange(of: items) { _, new in if !new.isEmpty { dismiss() } }
            }
            .padding(24)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }
}

/// Full-screen swipeable viewer with caption editing, delete and "Set as contact photo".
struct PhotoViewer: View {
    @ObservedObject var person: Person
    let startIndex: Int
    @State private var index = 0
    @State private var caption = ""
    @State private var confirmDelete = false
    @State private var settingPhoto = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let photos = person.photoList
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if photos.isEmpty {
                    Text("No photos").foregroundStyle(.white)
                } else {
                    TabView(selection: $index) {
                        ForEach(Array(photos.enumerated()), id: \.element.objectID) { i, ph in
                            Group {
                                if let d = ph.imageData, let ui = UIImage(data: d) {
                                    Image(uiImage: ui).resizable().scaledToFit()
                                } else { ProgressView() }
                            }
                            .tag(i)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .automatic))
                }
            }
            .safeAreaInset(edge: .bottom) {
                if photos.indices.contains(index) {
                    let ph = photos[index]
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Add a caption", text: $caption, axis: .vertical)
                            .onSubmit { ph.caption = caption; person.managedObjectContext?.saveIfNeeded() }
                            .foregroundStyle(.white)
                        Text([ph.takenAt?.formatted(date: .abbreviated, time: .omitted) ?? "", ph.place ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.white.opacity(0.7))
                    }
                    .padding()
                    .glassSurface(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding()
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { savCaption(photos); dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { setAsContactPhoto(photos) } label: { Label("Set as contact photo", systemImage: "person.crop.circle") }
                        Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                    } label: { Image(systemName: settingPhoto ? "hourglass" : "ellipsis.circle") }
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
            .confirmationDialog("Delete this photo?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    guard photos.indices.contains(index) else { return }
                    person.managedObjectContext?.delete(photos[index])
                    person.managedObjectContext?.saveIfNeeded()
                    index = max(0, index - 1)
                    if person.photoList.isEmpty { dismiss() }
                }
            }
        }
        .onAppear { index = startIndex; caption = person.photoList[safe: startIndex]?.caption ?? "" }
        .onChange(of: index) { old, new in
            if let prev = person.photoList[safe: old] { prev.caption = caption }
            caption = person.photoList[safe: new]?.caption ?? ""
        }
    }

    private func savCaption(_ photos: [PersonPhoto]) {
        guard photos.indices.contains(index) else { return }
        photos[index].caption = caption
        person.managedObjectContext?.saveIfNeeded()
    }

    private func setAsContactPhoto(_ photos: [PersonPhoto]) {
        guard photos.indices.contains(index), let d = photos[index].imageData, let ui = UIImage(data: d) else { return }
        settingPhoto = true
        Task {
            let centered = await PhotoIntelligence.faceCentered(ui)
            person.photoData = ImageTools.normalized(centered, maxSide: 900)
            person.thumbnailData = ImageTools.thumbnail(from: centered)
            person.modifiedAt = .now
            person.managedObjectContext?.saveIfNeeded()
            settingPhoto = false
            AppRouter.shared.show(toast: "Contact photo updated")
        }
    }
}
