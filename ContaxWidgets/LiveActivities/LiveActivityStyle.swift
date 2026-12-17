import SwiftUI

/// Small self-contained styling helpers for Live Activities (the widget target can't use app code).
enum LAStyle {
    static let accent = Color(red: 0.051, green: 0.584, blue: 0.494)
    static let accentBright = Color(red: 0.239, green: 0.839, blue: 0.710)
    static let event = Color.purple

    static func gradient(for seed: String) -> LinearGradient {
        let pairs: [(Color, Color)] = [
            (.teal, .blue), (.pink, .orange), (.indigo, .purple), (.green, .mint),
            (.orange, .yellow), (.blue, .indigo), (.purple, .pink), (.mint, .teal),
        ]
        let idx = abs(seed.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }) % pairs.count
        return LinearGradient(colors: [pairs[idx].0, pairs[idx].1], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct LAInitials: View {
    let initials: String
    let seed: String
    var size: CGFloat = 36
    var body: some View {
        ZStack {
            Circle().fill(LAStyle.gradient(for: seed))
            Text(initials.isEmpty ? "?" : String(initials.prefix(2)))
                .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
