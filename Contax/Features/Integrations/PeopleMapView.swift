import CoreData
import CoreLocation
import MapKit
import SwiftUI

/// Where your people are: everyone clustered by city on a map. Cities are geocoded on device
/// (Apple Maps), cached, and throttled to stay inside the geocoder's rate limits.
struct PeopleMapView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "givenName", ascending: true)], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @State private var cache = CityGeocodeCache.shared
    @State private var position: MapCameraPosition = .automatic
    @State private var selected: CityCluster?
    @State private var query = ""
    /// Shown inside the People tab (its List | Map toggle): the tab owns the title.
    var embedded = false

    struct CityCluster: Identifiable, Hashable {
        var id: String { key }
        let key: String
        let name: String
        let coordinate: CLLocationCoordinate2D
        let people: [Person]
        static func == (a: CityCluster, b: CityCluster) -> Bool { a.key == b.key && a.people.count == b.people.count }
        func hash(into h: inout Hasher) { h.combine(key) }
    }

    private var grouped: [String: (name: String, country: String, people: [Person])] {
        var out: [String: (String, String, [Person])] = [:]
        for p in people {
            guard let city = TravelMode.city(of: p) else { continue }
            let country = (p.country?.isEmpty == false ? p.country : p.addressList.first?.country) ?? ""
            let key = CityGeocodeCache.key(city: city, country: country)
            var entry = out[key] ?? (city, country, [])
            entry.2.append(p)
            out[key] = entry
        }
        return out.mapValues { (name: $0.0, country: $0.1, people: $0.2) }
    }

    private var clusters: [CityCluster] {
        grouped.compactMap { key, v in
            guard let c = cache.coordinates[key] else { return nil }
            return CityCluster(key: key, name: v.name, coordinate: CLLocationCoordinate2D(latitude: c.lat, longitude: c.lon),
                               people: v.people.sorted { $0.warmth > $1.warmth })
        }
        .filter { query.isEmpty || $0.name.folded.contains(query.folded) || $0.people.contains { $0.displayName.folded.contains(query.folded) } }
        .sorted { $0.people.count > $1.people.count }
    }

    private var unplacedCount: Int { people.count - grouped.values.reduce(0) { $0 + $1.people.count } }

    var body: some View {
        Map(position: $position, selection: $selected) {
            ForEach(clusters) { c in
                Annotation(c.name, coordinate: c.coordinate, anchor: .bottom) {
                    ClusterPin(cluster: c, isSelected: selected == c)
                        .onTapGesture { selected = c }
                }
                .tag(c)
            }
        }
        .mapStyle(.standard(elevation: .realistic, pointsOfInterest: .excludingAll))
        .mapControls { MapCompass(); MapScaleView() }
        .modifier(MapTitle(embedded: embedded))
        .searchable(text: $query, prompt: "City or name")
        .onSubmit(of: .search) {
            if let first = clusters.first {
                withAnimation(.smooth) { position = .region(MKCoordinateRegion(center: first.coordinate, span: .init(latitudeDelta: 2, longitudeDelta: 2))) }
                selected = first
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                if cache.isWorking { ProgressView().controlSize(.small) }
                Text(statusLine).font(.footnote.weight(.medium))
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .glassCapsule(interactive: false)
            .padding(.bottom, 8)
        }
        .sheet(item: $selected) { c in
            NavigationStack {
                List(c.people) { p in
                    Button {
                        selected = nil
                        router.open(person: p)
                    } label: { PersonRow(person: p, detail: p.subtitle) }
                    .buttonStyle(.plain)
                }
                .navigationTitle(c.name)
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
        .task(id: grouped.count) {
            let pending = grouped.map { (key: $0.key, city: $0.value.name, country: $0.value.country) }
            await cache.geocode(pending)
        }
    }

    private var statusLine: String {
        let placed = clusters.reduce(0) { $0 + $1.people.count }
        if cache.isWorking { return "Placing \(grouped.count) cities…" }
        var s = "\(placed) people in \(clusters.count) \(clusters.count == 1 ? "city" : "cities")"
        if unplacedCount > 0 { s += " · \(unplacedCount) without a city" }
        return s
    }
}

private struct MapTitle: ViewModifier {
    let embedded: Bool
    func body(content: Content) -> some View {
        if embedded {
            content
        } else {
            content.navigationTitle("People Map").navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct ClusterPin: View {
    let cluster: PeopleMapView.CityCluster
    let isSelected: Bool
    var body: some View {
        VStack(spacing: 2) {
            ZStack(alignment: .topTrailing) {
                AvatarStack(people: cluster.people, size: 30, max: 3)
                    .padding(4)
                    .background(.regularMaterial, in: Capsule())
                if cluster.people.count > 1 {
                    Text("\(cluster.people.count)")
                        .font(.caption2.weight(.bold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.accentColor, in: Capsule())
                        .offset(x: 6, y: -6)
                }
            }
            .scaleEffect(isSelected ? 1.15 : 1)
            .animation(.spring(duration: 0.3), value: isSelected)
            Image(systemName: "triangle.fill")
                .font(.system(size: 8))
                .foregroundStyle(.regularMaterial)
                .rotationEffect(.degrees(180))
                .offset(y: -4)
        }
        .accessibilityElement()
        .accessibilityLabel("\(cluster.name), \(cluster.people.count) people")
    }
}

/// On-disk cache of city → coordinate.
@MainActor
@Observable
final class CityGeocodeCache {
    static let shared = CityGeocodeCache()

    struct Coordinate: Codable { var lat: Double; var lon: Double }

    private(set) var coordinates: [String: Coordinate] = [:]
    private(set) var isWorking = false
    private var failed: Set<String> = []
    private let url: URL

    init() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        url = dir.appendingPathComponent("contax-city-geocodes.json")
        if let d = try? Data(contentsOf: url), let c = try? JSONDecoder().decode([String: Coordinate].self, from: d) { coordinates = c }
    }

    static func key(city: String, country: String) -> String { "\(city.folded)|\(country.folded)" }

    func geocode(_ items: [(key: String, city: String, country: String)]) async {
        let todo = items.filter { coordinates[$0.key] == nil && !failed.contains($0.key) }
        guard !todo.isEmpty, !isWorking else { return }
        isWorking = true
        defer { isWorking = false; persist() }
        let geocoder = CLGeocoder()
        for (i, item) in todo.prefix(45).enumerated() {
            if Task.isCancelled { break }
            let q = [item.city, item.country].filter { !$0.isEmpty }.joined(separator: ", ")
            if let loc = try? await geocoder.geocodeAddressString(q).first?.location {
                coordinates[item.key] = Coordinate(lat: loc.coordinate.latitude, lon: loc.coordinate.longitude)
            } else {
                failed.insert(item.key)
            }
            if i % 10 == 9 { persist() }
            try? await Task.sleep(for: .milliseconds(700))
        }
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(coordinates) { try? d.write(to: url, options: .atomic) }
    }
}
