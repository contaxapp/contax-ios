import SwiftUI

/// Places the interactive tour can point at. Views mark themselves with `.tourAnchor(.x)`;
/// the tour overlay reads their frames through `TourAnchorKey` and spotlights them.
enum TourStop: String, CaseIterable, Hashable {
    case forYouToday        // the For You briefing (or its caught-up state)
    case forYouComingUp     // For You's "Celebrations this week" section
    case addButton          // the + button (quick add / speak / scan)
    case peopleTab
    case personCircle       // circle chip on a person screen
    case personActions      // call / message / log action bar
    case groupsTab
    case searchTab          // unified search (questions work too)
    case orbitEntry         // wherever Orbit is opened from
}

struct TourAnchorKey: PreferenceKey {
    static let defaultValue: [TourStop: Anchor<CGRect>] = [:]
    static func reduce(value: inout [TourStop: Anchor<CGRect>], nextValue: () -> [TourStop: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

extension View {
    /// Marks this view as a stop on the interactive tour.
    /// Reports its on-screen frame to `TourAnchorRegistry`, because preferences don't
    /// reliably travel up through TabView / NavigationStack to the root tour overlay.
    func tourAnchor(_ stop: TourStop) -> some View {
        modifier(TourAnchorReporter(stop: stop))
    }
}

/// Window-space frames of the tour stops currently on screen.
///
/// Frames are recorded in `latest` (not observed) all the time and only published to the observed `frames`
/// while the tour runs. Before, every scroll frame and every toolbar glass animation wrote to observed state
/// (`frames` and the reporter's own `@State`), re-rendering the anchored views (For You sections, toolbar
/// `+` menus) continuously; a toolbar item rebuilt mid-tap drops the tap.
@MainActor
@Observable
final class TourAnchorRegistry {
    static let shared = TourAnchorRegistry()
    var frames: [TourStop: CGRect] = [:]
    @ObservationIgnored private(set) var latest: [TourStop: CGRect] = [:]
    @ObservationIgnored var isPublishing = false

    func record(_ frame: CGRect?, for stop: TourStop, replacing old: CGRect? = nil) {
        if let frame {
            latest[stop] = frame
        } else if let old, latest[stop] == old {
            latest[stop] = nil
        } else if old != nil {
            return
        }
        guard isPublishing, frames[stop] != latest[stop] else { return }
        frames[stop] = latest[stop]
    }

    func setPublishing(_ on: Bool) {
        isPublishing = on
        frames = on ? latest : [:]
    }
}

private final class FrameBox { var last: CGRect? }

private struct TourAnchorReporter: ViewModifier {
    let stop: TourStop
    /// A reference box: writing to it doesn't invalidate the view (an `@State CGRect` did, every frame).
    @State private var box = FrameBox()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                box.last = frame
                TourAnchorRegistry.shared.record(frame, for: stop)
            }
            .onDisappear {
                // Only clear if another view with the same stop hasn't taken over.
                TourAnchorRegistry.shared.record(nil, for: stop, replacing: box.last)
            }
    }
}
