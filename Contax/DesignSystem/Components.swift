import SwiftUI

// MARK: - Palette

enum Palette {
    static let names = ["teal", "blue", "indigo", "purple", "pink", "red", "orange", "yellow", "green", "mint", "brown", "gray"]

    static func color(_ name: String?) -> Color {
        switch name ?? "" {
        case "blue": .blue
        case "indigo": .indigo
        case "purple": .purple
        case "pink": .pink
        case "red": .red
        case "orange": .orange
        case "yellow": .yellow
        case "green": .green
        case "mint": .mint
        case "brown": .brown
        case "gray": .gray
        default: .teal
        }
    }

    /// Stable avatar gradient for a name.
    static func avatarGradient(for seed: String) -> LinearGradient {
        let pairs: [(Color, Color)] = [
            (.teal, .blue), (.pink, .orange), (.indigo, .purple), (.green, .mint),
            (.orange, .yellow), (.blue, .indigo), (.purple, .pink), (.mint, .teal),
        ]
        let idx = abs(seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }) % pairs.count
        return LinearGradient(colors: [pairs[idx].0, pairs[idx].1], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

extension ContactGroup {
    var color: Color { Palette.color(colorName) }
    var symbol: String { symbolName?.isEmpty == false ? symbolName! : "person.3.fill" }
}

// MARK: - Avatar

struct AvatarView: View {
    let imageData: Data?
    let initials: String
    let seed: String
    var size: CGFloat = 44

    init(person: Person, size: CGFloat = 44) {
        imageData = person.thumbnailData ?? person.photoData
        initials = person.initials
        seed = person.displayName
        self.size = size
    }

    init(snapshot: PersonSnapshot, imageData: Data? = nil, size: CGFloat = 44) {
        self.imageData = imageData
        initials = snapshot.initials
        seed = snapshot.displayName
        self.size = size
    }

    init(initials: String, seed: String, imageData: Data? = nil, size: CGFloat = 44) {
        self.initials = initials
        self.seed = seed
        self.imageData = imageData
        self.size = size
    }

    @State private var decoded: (key: String, image: UIImage)?
    @Environment(\.displayScale) private var displayScale

    private var pixelSize: Int { Int((size * max(displayScale, 1)).rounded(.up)) }

    /// Cached, display-sized image. Small thumbnails decode inline on a miss (no initials flash); large
    /// photos decode off the main thread in `.task`.
    private var image: UIImage? {
        guard let imageData else { return nil }
        if let hit = AvatarImageCache.cached(imageData, pixelSize: pixelSize) { return hit }
        if let decoded, decoded.key == AvatarImageCache.key(for: imageData, pixelSize: pixelSize) as String { return decoded.image }
        if imageData.count <= 96 * 1024 { return AvatarImageCache.decode(imageData, pixelSize: pixelSize) }
        return nil
    }

    var body: some View {
        Group {
            if let ui = image {
                Image(uiImage: ui).resizable().scaledToFill()
            } else {
                ZStack {
                    Palette.avatarGradient(for: seed)
                    Text(initials.prefix(2))
                        .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.5)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: imageData.map { AvatarImageCache.key(for: $0, pixelSize: pixelSize) as String }) {
            guard let data = imageData else { decoded = nil; return }
            guard AvatarImageCache.cached(data, pixelSize: pixelSize) == nil else { return }
            let px = pixelSize
            let key = AvatarImageCache.key(for: data, pixelSize: px) as String
            if let img = await Task.detached(priority: .userInitiated, operation: { AvatarImageCache.decode(data, pixelSize: px) }).value {
                decoded = (key, img)
            }
        }
    }
}

/// Overlapping avatars for groups.
struct AvatarStack: View {
    let people: [Person]
    var size: CGFloat = 28
    var max: Int = 4

    var body: some View {
        HStack(spacing: -size * 0.32) {
            ForEach(Array(people.prefix(max).enumerated()), id: \.offset) { _, p in
                AvatarView(person: p, size: size)
                    .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
            }
            if people.count > max {
                Text("+\(people.count - max)")
                    .font(.caption2.weight(.semibold))
                    .frame(width: size, height: size)
                    .background(Color(.tertiarySystemFill), in: Circle())
                    .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
            }
        }
    }
}

// MARK: - Group icon

struct GroupIcon: View {
    let group: ContactGroup
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            if let data = group.imageData, let ui = UIImage(data: data) {
                Image(uiImage: ui).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [group.color, group.color.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: group.symbol)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
    }
}

// MARK: - Chips

struct Chip: View {
    let title: String
    var symbol: String? = nil
    var tint: Color = .accentColor
    var selected: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(title).lineLimit(1)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .foregroundStyle(selected ? Color.white : tint)
        .background(selected ? AnyShapeStyle(tint) : AnyShapeStyle(tint.opacity(0.12)), in: Capsule())
    }
}

struct PremiumBadge: View {
    var body: some View {
        // A single capsule. (A `Label` here gets split into two capsules inside Form/Toggle rows.)
        HStack(spacing: 3) {
            Image(systemName: "crown.fill")
            Text("Premium")
        }
        .font(.caption2.weight(.bold))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .foregroundStyle(.orange)
        .background(.orange.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Premium")
    }
}

// MARK: - Layout helpers

/// Wrapping horizontal layout for chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    /// A child's size, never wider than the row: children get a bounded proposal so long labels
    /// truncate or wrap instead of pushing the layout (and its container) past the screen edge.
    private func size(of s: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let ideal = s.sizeThatFits(.unspecified)
        guard maxWidth.isFinite, ideal.width > maxWidth else { return ideal }
        let bounded = s.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        return CGSize(width: min(bounded.width, maxWidth), height: bounded.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, width: CGFloat = 0
        for s in subviews {
            let size = size(of: s, maxWidth: maxWidth)
            if x + size.width > maxWidth, x > 0 { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            width = max(width, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(width, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for s in subviews {
            let size = size(of: s, maxWidth: bounds.width)
            if x + size.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct SectionTitle: View {
    let title: String
    var symbol: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if let symbol { Image(systemName: symbol).foregroundStyle(.secondary) }
            Text(title).font(.title3.weight(.semibold))
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action).font(.subheadline.weight(.medium))
            }
        }
        .padding(.horizontal, 4)
    }
}

struct StatTile: View {
    let value: String
    let label: String
    var symbol: String
    var tint: Color = .accentColor

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol).font(.headline).foregroundStyle(tint)
            Text(value).font(.title2.weight(.bold)).monospacedDigit().contentTransition(.numericText())
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .card(padding: 14)
    }
}

/// Circular completeness ring.
struct CompletenessRing: View {
    let score: Double
    var size: CGFloat = 28
    var body: some View {
        ZStack {
            Circle().stroke(Color(.tertiarySystemFill), lineWidth: 3)
            Circle().trim(from: 0, to: score)
                .stroke(score >= 0.75 ? Color.green : score >= 0.5 ? Color.orange : Color.red, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int(score * 100))").font(.system(size: size * 0.32, weight: .bold, design: .rounded)).monospacedDigit()
        }
        .frame(width: size, height: size)
        .accessibilityLabel("\(Int(score * 100)) percent complete")
    }
}

/// Floating toast shown at the top of the app.
struct ToastView: View {
    let message: String
    var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .glassCapsule(interactive: false)
            .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
    }
}

/// Person row used in lists across the app.
struct PersonRow: View {
    @ObservedObject var person: Person
    var detail: String? = nil
    var showAccessLevel = true

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(person: person, size: 42)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(person.displayName).font(.body.weight(.medium)).lineLimit(1)
                    if person.isFavorite { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow) }
                }
                let line = detail ?? person.subtitle
                if !line.isEmpty {
                    Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if showAccessLevel, let level = person.accessLevel, Preferences.shared.showAccessLevels {
                Image(systemName: level.symbol)
                    .font(.caption)
                    .foregroundStyle(level.color)
                    .accessibilityLabel(level.displayName)
            }
        }
        .contentShape(Rectangle())
    }
}


/// Avatar with a warmth ring. Use anywhere a person's relationship health should be glanceable.
struct WarmthAvatar: View {
    @ObservedObject var person: Person
    var size: CGFloat = 48
    var body: some View {
        AvatarView(person: person, size: size)
            .padding(size * 0.06)
            .overlay {
                Circle()
                    .trim(from: 0, to: max(0.04, person.warmth))
                    .stroke(Warmth.color(person.warmth), style: StrokeStyle(lineWidth: max(2, size * 0.06), lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .accessibilityElement()
            .accessibilityLabel("\(person.displayName), relationship \(person.warmthLabel.lowercased())")
    }
}

