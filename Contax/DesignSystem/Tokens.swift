import SwiftUI

/// Spacing scale. Use these instead of ad-hoc numbers so every screen breathes the same way.
enum Spacing {
    /// 4: tight gaps inside a label (icon ↔ text).
    static let xxs: CGFloat = 4
    /// 8: between lines of related text.
    static let xs: CGFloat = 8
    /// 12: inside rows and between chips.
    static let s: CGFloat = 12
    /// 16: card padding and screen margins.
    static let m: CGFloat = 16
    /// 24: between sections on a screen.
    static let l: CGFloat = 24
    /// 32: before/after hero areas.
    static let xl: CGFloat = 32
}

/// Corner radius scale (all continuous).
enum Radius {
    /// 8: icon tiles in rows.
    static let icon: CGFloat = 8
    /// 12: small controls and chips with corners.
    static let control: CGFloat = 12
    /// 20: cards and tiles.
    static let card: CGFloat = 20
    /// 28: hero surfaces and sheets' feature art.
    static let hero: CGFloat = 28
}

/// Consistent section header used on scrolling screens (For You, People strips, sheets).
struct SectionHeader: View {
    let title: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title3.weight(.semibold))
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action).font(.subheadline.weight(.medium))
            }
        }
        .padding(.horizontal, Spacing.xxs)
        .accessibilityAddTraits(.isHeader)
    }
}
