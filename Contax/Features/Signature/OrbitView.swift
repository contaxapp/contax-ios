import CoreData
import SwiftUI

// MARK: - Model

/// A person positioned in Orbit. Precomputed once per data change so the 30 fps renderer only does trig.
struct OrbitNode: Identifiable {
    let id: NSManagedObjectID
    let uuid: UUID
    let ring: Int
    let baseAngle: Double
    let warmth: Double
    let overdue: Bool
    let name: String
    let initials: String
    let groupIDs: Set<NSManagedObjectID>
    let searchKey: String
    let tint: Color
}

/// Image cache that doesn't trigger SwiftUI updates.
final class OrbitImageCache {
    var images: [UUID: UIImage] = [:]
    var me: UIImage?
}

enum OrbitGeometry {
    static let ringFractions: [CGFloat] = [0.22, 0.40, 0.58, 0.76, 0.93]
    static let driftFraction: CGFloat = 0.085

    static func unit(for size: CGSize, scale: CGFloat) -> CGFloat {
        min(size.width, size.height) / 2 * 0.9 * scale
    }

    static func angularSpeed(ring: Int) -> Double {
        // Inner rings orbit a little faster — like a solar system.
        (2 * .pi) / (220 + Double(ring) * 110)
    }

    static func position(of node: OrbitNode, t: Double, size: CGSize, scale: CGFloat, pan: CGSize) -> CGPoint {
        let center = CGPoint(x: size.width / 2 + pan.width, y: size.height / 2 + pan.height)
        let r = (ringFractions[min(node.ring, 4)] + CGFloat(1 - node.warmth) * driftFraction) * unit(for: size, scale: scale)
        let a = node.baseAngle + t * angularSpeed(ring: node.ring)
        return CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
    }

    /// Small networks show faces at the default zoom; large ones start as dots and reveal faces on zoom.
    static func nodeDiameter(scale: CGFloat, count: Int = 0) -> CGFloat {
        let base: CGFloat = count < 30 ? 30 : count < 80 ? 24 : 9
        return min(max(base * scale, 6), 46)
    }

    static func stableAngle(_ id: UUID) -> Double {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        let v = bytes.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Double(v % 100_000) / 100_000 * 2 * .pi
    }
}

// MARK: - View

/// Orbit: a living map of your relationships. You're at the centre; your circles are rings;
/// people drift outward as the relationship cools.
struct OrbitView: View {
    @Environment(\.managedObjectContext) private var ctx
    @Environment(AppRouter.self) private var router
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    @FetchRequest(sortDescriptors: [], predicate: DataStore.activePeoplePredicate)
    private var people: FetchedResults<Person>

    @State private var nodes: [OrbitNode] = []
    @State private var cache = OrbitImageCache()
    @State private var ringNames: [String] = ["Core", "Circle", "Network", "Orbit", "No circle"]
    @State private var startDate = Date()

    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var basePan: CGSize = .zero
    @State private var canvasSize: CGSize = .zero

    @State private var selectedID: NSManagedObjectID?
    @State private var ringFilter: Int?
    @State private var groupFilter: NSManagedObjectID?
    @State private var query = ""
    @State private var drifterCursor = 0
    @State private var tapTick = 0

    private var drifters: [OrbitNode] {
        nodes.filter(\.overdue).sorted { $0.warmth < $1.warmth }
    }

    private var hasFilter: Bool { ringFilter != nil || groupFilter != nil || !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private func matches(_ n: OrbitNode) -> Bool {
        if let ringFilter, n.ring != ringFilter { return false }
        if let groupFilter, !n.groupIDs.contains(groupFilter) { return false }
        let q = query.folded
        if !q.isEmpty, !n.searchKey.contains(q) { return false }
        return true
    }

    var body: some View {
        ZStack {
            OrbitBackdrop()
            orbitCanvas
            VStack(spacing: 0) {
                header
                Spacer()
                if let id = selectedID, let person = try? ctx.existingObject(with: id) as? Person, !person.isDeleted {
                    OrbitCallout(person: person, onClose: { withAnimation(.spring) { selectedID = nil } })
                        .id(id)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    legend.padding(.bottom, 12)
                }
            }
        }
        .navigationTitle("Orbit")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Find someone in your orbit")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Circle", selection: $ringFilter) {
                        Text("All circles").tag(Int?.none)
                        ForEach(0..<ringNames.count, id: \.self) { i in Text(ringNames[i]).tag(Int?.some(i)) }
                    }
                    Picker("Group", selection: $groupFilter) {
                        Text("All groups").tag(NSManagedObjectID?.none)
                        ForEach(DataStore.groups(in: ctx).filter { $0.kind != .accessLevel }) { g in
                            Label(g.displayName, systemImage: g.symbol).tag(NSManagedObjectID?.some(g.objectID))
                        }
                    }
                    Divider()
                    Button("Reset view", systemImage: "scope") { resetView() }
                } label: {
                    Image(systemName: hasFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel("Filter Orbit")
            }
        }
        .onAppear(perform: rebuild)
        .onChange(of: people.count) { _, _ in rebuild() }
        .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)) { _ in rebuild() }
        .sensoryFeedback(.selection, trigger: selectedID)
        .accessibilityRepresentation { accessibleList }
    }

    // MARK: Canvas

    private var orbitCanvas: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
                let t = reduceMotion ? 0 : timeline.date.timeIntervalSince(startDate)
                Canvas { context, size in
                    draw(in: &context, size: size, t: t)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                MagnifyGesture()
                    .onChanged { v in scale = min(max(baseScale * v.magnification, 0.6), 6) }
                    .onEnded { _ in baseScale = scale }
                    .simultaneously(with:
                        DragGesture(minimumDistance: 6)
                            .onChanged { v in pan = CGSize(width: basePan.width + v.translation.width, height: basePan.height + v.translation.height) }
                            .onEnded { _ in basePan = pan })
            )
            .onTapGesture(count: 2) { withAnimation(.spring(duration: 0.5)) { resetView() } }
            .simultaneousGesture(SpatialTapGesture().onEnded { v in handleTap(at: v.location, size: geo.size) })
            .onAppear { canvasSize = geo.size }
            .onChange(of: geo.size) { _, s in canvasSize = s }
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, t: Double) {
        let unit = OrbitGeometry.unit(for: size, scale: scale)
        let center = CGPoint(x: size.width / 2 + pan.width, y: size.height / 2 + pan.height)
        let ringColor = scheme == .dark ? Color.white : Color.black

        // Rings + labels
        for (i, f) in OrbitGeometry.ringFractions.enumerated() {
            let r = f * unit
            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            let emphasised = ringFilter == nil || ringFilter == i
            context.stroke(Path(ellipseIn: rect), with: .color(ringColor.opacity(emphasised ? (i == 4 ? 0.06 : 0.10) : 0.03)),
                           style: StrokeStyle(lineWidth: 1, dash: i == 4 ? [3, 5] : []))
        }
        // Ring labels sit on small pills at the top of each ring, drawn under people so a person
        // orbiting past is never hidden by a label.
        func drawRingLabels() {
            guard scale > 0.8 else { return }
            for (i, f) in OrbitGeometry.ringFractions.enumerated() where i < ringNames.count {
                let r = f * unit
                let a = -Double.pi / 2
                let pt = CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
                let text = context.resolve(Text(ringNames[i].uppercased()).font(.system(size: 9, weight: .bold)).tracking(1.1)
                    .foregroundStyle(ringColor.opacity(0.62)))
                let sz = text.measure(in: CGSize(width: 200, height: 40))
                let pill = CGRect(x: pt.x - sz.width / 2 - 7, y: pt.y - sz.height / 2 - 3, width: sz.width + 14, height: sz.height + 6)
                context.fill(Path(roundedRect: pill, cornerRadius: pill.height / 2),
                             with: .color(scheme == .dark ? Color(white: 0.12).opacity(0.92) : Color.white.opacity(0.92)))
                context.draw(text, at: pt)
            }
        }

        drawRingLabels()

        // People
        let d = OrbitGeometry.nodeDiameter(scale: scale, count: nodes.count)
        let showFaces = d >= 22
        for node in nodes {
            let p = OrbitGeometry.position(of: node, t: t, size: size, scale: scale, pan: pan)
            guard p.x > -d, p.y > -d, p.x < size.width + d, p.y < size.height + d else { continue }
            let dim = hasFilter && !matches(node)
            var layer = context
            layer.opacity = dim ? 0.12 : 1
            let rect = CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)
            let warmthColor = Warmth.color(node.warmth)

            if node.overdue && !dim {
                let pulse = reduceMotion ? 0.5 : (sin(t * 2.2 + node.baseAngle * 3) + 1) / 2
                let halo = d / 2 + 3 + CGFloat(pulse) * 4
                layer.fill(Path(ellipseIn: CGRect(x: p.x - halo, y: p.y - halo, width: halo * 2, height: halo * 2)),
                           with: .color(warmthColor.opacity(0.18 + 0.2 * pulse)))
            }

            if showFaces {
                if let img = cache.images[node.uuid] {
                    var clipped = layer
                    clipped.clip(to: Path(ellipseIn: rect))
                    clipped.draw(Image(uiImage: img), in: rect)
                } else {
                    layer.fill(Path(ellipseIn: rect), with: .linearGradient(Gradient(colors: [node.tint, node.tint.opacity(0.65)]),
                                                                            startPoint: rect.origin, endPoint: CGPoint(x: rect.maxX, y: rect.maxY)))
                    let txt = layer.resolve(Text(node.initials).font(.system(size: d * 0.36, weight: .semibold, design: .rounded)).foregroundStyle(.white))
                    layer.draw(txt, at: p)
                }
                layer.stroke(Path(ellipseIn: rect.insetBy(dx: -1.5, dy: -1.5)), with: .color(warmthColor), lineWidth: 2)
                if selectedID == node.id {
                    layer.stroke(Path(ellipseIn: rect.insetBy(dx: -5, dy: -5)), with: .color(.accentColor), lineWidth: 2.5)
                }
                if scale > 2.4 {
                    let name = layer.resolve(Text(node.name.components(separatedBy: " ").first ?? node.name)
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(ringColor.opacity(0.75)))
                    layer.draw(name, at: CGPoint(x: p.x, y: rect.maxY + 8))
                }
            } else {
                layer.fill(Path(ellipseIn: rect), with: .color(warmthColor))
                if selectedID == node.id {
                    layer.stroke(Path(ellipseIn: rect.insetBy(dx: -4, dy: -4)), with: .color(.accentColor), lineWidth: 2)
                }
            }
        }

        // You, at the centre.
        let meD = max(36, min(64, 44 * scale))
        let meRect = CGRect(x: center.x - meD / 2, y: center.y - meD / 2, width: meD, height: meD)
        context.fill(Path(ellipseIn: meRect.insetBy(dx: -10, dy: -10)), with: .radialGradient(
            Gradient(colors: [Color.accentColor.opacity(0.35), .clear]), center: center, startRadius: meD / 2, endRadius: meD / 2 + 22))
        if let me = cache.me {
            var c = context
            c.clip(to: Path(ellipseIn: meRect))
            c.draw(Image(uiImage: me), in: meRect)
        } else {
            context.fill(Path(ellipseIn: meRect), with: .color(.accentColor))
            context.draw(context.resolve(Text("You").font(.system(size: meD * 0.28, weight: .bold, design: .rounded)).foregroundStyle(.white)), at: center)
        }
        context.stroke(Path(ellipseIn: meRect), with: .color(.white.opacity(0.9)), lineWidth: 2)
    }

    // MARK: Overlays

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(drifters.isEmpty ? "Everyone's in orbit" : "\(drifters.count) drifting away")
                    .font(.headline)
                    .contentTransition(.numericText())
                Text("\(nodes.count) people · drag, pinch, tap")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !drifters.isEmpty {
                Button {
                    focusNextDrifter()
                } label: {
                    Label("Reconnect", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.weight(.semibold))
                }
                .prominentButtonStyle()
                .accessibilityHint("Selects the next person you've drifted from")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassSurface(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal)
        .padding(.top, 6)
    }

    private var legend: some View {
        HStack(spacing: 8) {
            Text("Warm").font(.caption2.weight(.medium))
            LinearGradient(colors: stride(from: 1.0, through: 0.0, by: -0.25).map { Warmth.color($0) }, startPoint: .leading, endPoint: .trailing)
                .frame(width: 90, height: 6)
                .clipShape(Capsule())
            Text("Drifting").font(.caption2.weight(.medium))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .glassCapsule(interactive: false)
        .accessibilityHidden(true)
    }

    private var accessibleList: some View {
        List {
            ForEach(0..<OrbitGeometry.ringFractions.count, id: \.self) { ring in
                let inRing = nodes.filter { $0.ring == ring }.sorted { $0.warmth > $1.warmth }
                if !inRing.isEmpty {
                    Section(ring < ringNames.count ? ringNames[ring] : "Other") {
                        ForEach(inRing) { n in
                            Button("\(n.name), \(n.overdue ? "drifting" : "in touch")") { router.push(.person(n.id)) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Behaviour

    private func rebuild() {
        let levels = DataStore.groups(in: ctx, kind: .accessLevel).sorted { $0.accessRank < $1.accessRank }
        var names = levels.prefix(4).map(\.displayName)
        while names.count < 4 { names.append(["Core", "Circle", "Network", "Orbit"][names.count]) }
        ringNames = names + ["No circle"]
        let rankToRing = Dictionary(uniqueKeysWithValues: levels.prefix(4).enumerated().map { ($1.objectID, $0) })

        var built: [OrbitNode] = []
        built.reserveCapacity(people.count)
        for p in people where !p.isDeleted {
            let ring = p.accessLevel.flatMap { rankToRing[$0.objectID] } ?? 4
            built.append(OrbitNode(
                id: p.objectID, uuid: p.uuid, ring: ring, baseAngle: OrbitGeometry.stableAngle(p.uuid),
                warmth: p.warmth, overdue: p.isDueForReconnect, name: p.displayName, initials: p.initials,
                groupIDs: Set(p.groupList.map(\.objectID)),
                searchKey: [p.displayName, p.organization ?? "", p.city ?? "", p.metEvent ?? ""].joined(separator: " ").folded,
                tint: OrbitView.tint(for: p.displayName)))
            if cache.images[p.uuid] == nil, let data = p.thumbnailData ?? p.photoData, let img = UIImage(data: data) {
                cache.images[p.uuid] = img.preparingThumbnail(of: CGSize(width: 96, height: 96)) ?? img
            }
        }
        if let me = DataStore.me(in: ctx), let data = me.thumbnailData ?? me.photoData, let img = UIImage(data: data) {
            cache.me = img.preparingThumbnail(of: CGSize(width: 128, height: 128)) ?? img
        }
        nodes = built
    }

    static func tint(for seed: String) -> Color {
        let colors: [Color] = [.teal, .pink, .indigo, .green, .orange, .blue, .purple, .mint]
        let idx = abs(seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }) % colors.count
        return colors[idx]
    }

    private func currentT() -> Double {
        reduceMotion ? 0 : Date().timeIntervalSince(startDate)
    }

    private func handleTap(at point: CGPoint, size: CGSize) {
        let t = currentT()
        let d = OrbitGeometry.nodeDiameter(scale: scale, count: nodes.count)
        let threshold = max(d / 2 + 8, 16)
        var best: (OrbitNode, CGFloat)?
        for n in nodes where !hasFilter || matches(n) {
            let p = OrbitGeometry.position(of: n, t: t, size: size, scale: scale, pan: pan)
            let dist = hypot(p.x - point.x, p.y - point.y)
            if dist < threshold, dist < (best?.1 ?? .infinity) { best = (n, dist) }
        }
        withAnimation(.spring(duration: 0.35)) {
            selectedID = best?.0.id
        }
    }

    private func focusNextDrifter() {
        let list = drifters
        guard !list.isEmpty else { return }
        let node = list[drifterCursor % list.count]
        drifterCursor += 1
        let size = canvasSize == .zero ? CGSize(width: 390, height: 700) : canvasSize
        let targetScale = max(scale, 2.2)
        let p = OrbitGeometry.position(of: node, t: currentT(), size: size, scale: targetScale, pan: .zero)
        withAnimation(.spring(duration: 0.6)) {
            scale = targetScale
            baseScale = targetScale
            pan = CGSize(width: size.width / 2 - p.x, height: size.height / 2 - p.y - 60)
            basePan = pan
            selectedID = node.id
        }
    }

    private func resetView() {
        scale = 1; baseScale = 1; pan = .zero; basePan = .zero
    }
}

// MARK: - Callout

private struct OrbitCallout: View {
    @ObservedObject var person: Person
    let onClose: () -> Void
    @Environment(AppRouter.self) private var router
    @State private var opener: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                WarmthAvatar(person: person, size: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.displayName).font(.headline).lineLimit(1)
                    Text(lastLine).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.caption.weight(.bold)).padding(8)
                }
                .glassCircle()
                .accessibilityLabel("Close")
            }
            Group {
                if let opener {
                    Label(opener, systemImage: "sparkles")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                } else {
                    SkeletonLine(width: 220).shimmering()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            GlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    if let phone = person.phoneList.first?.value {
                        actionButton("Message", "message.fill") {
                            Communicator.openMessages(phone, body: opener)
                            DataStore.logInteraction(.message, with: person, summary: "Reached out from Orbit")
                            person.managedObjectContext?.saveIfNeeded()
                        }
                        actionButton("Call", "phone.fill") { Communicator.call(phone, person: person) }
                    }
                    actionButton("Log", "plus.bubble.fill") { router.sheet = .logInteraction(person.objectID, nil) }
                    actionButton("Open", "arrow.up.right") { router.push(.person(person.objectID)) }
                }
            }
        }
        .padding(16)
        .glassSurface(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .task { opener = await ConversationStarters.starters(for: person, count: 1).first ?? "Say hi 👋" }
    }

    private var lastLine: String {
        let since = person.lastTouch == .distantPast ? "Never talked" : "\(ReconnectEngine.humanDuration(days: person.daysSinceTouch)) since you talked"
        return "\(person.warmthLabel) · \(since)"
    }

    private func actionButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.body.weight(.semibold))
                Text(title).font(.caption2.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .glassSurface(in: RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: true)
        .buttonStyle(.plain)
    }
}
