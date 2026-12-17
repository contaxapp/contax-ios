import CoreData
import SwiftUI

// Zoom navigation transitions (iOS 18+). Sources (avatars, cards) and destinations must share one
// namespace, injected at the NavigationStack with `.providesZoomNamespace()`. When no namespace is
// in the environment these modifiers are no-ops, so they're safe to use anywhere.

private struct ZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var zoomNamespace: Namespace.ID? {
        get { self[ZoomNamespaceKey.self] }
        set { self[ZoomNamespaceKey.self] = newValue }
    }
}

private struct ZoomNamespaceProvider: ViewModifier {
    @Namespace private var ns
    func body(content: Content) -> some View {
        content.environment(\.zoomNamespace, ns)
    }
}

private struct HomeZoomSource: ViewModifier {
    let id: AnyHashable
    @Environment(\.zoomNamespace) private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if let ns, !reduceMotion {
            content.matchedTransitionSource(id: id, in: ns)
        } else {
            content
        }
    }
}

private struct HomeZoomDestination: ViewModifier {
    let id: AnyHashable
    @Environment(\.zoomNamespace) private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if let ns, !reduceMotion {
            content.navigationTransition(.zoom(sourceID: id, in: ns))
        } else {
            content
        }
    }
}

extension View {
    /// Apply once on (or around) the NavigationStack.
    func providesZoomNamespace() -> some View { modifier(ZoomNamespaceProvider()) }
    /// Mark a tappable view as the source of a zoom into `id` (use the `Route` value).
    func zoomSource(_ id: some Hashable) -> some View { modifier(HomeZoomSource(id: AnyHashable(id))) }
    /// Apply on the pushed destination with the same `id`.
    func zoomDestination(_ id: some Hashable) -> some View { modifier(HomeZoomDestination(id: AnyHashable(id))) }
}

// MARK: - Person zoom (uses the People area's PeopleZoom plumbing; PersonDetailView is the destination)

private struct HomePersonZoom: ViewModifier {
    let id: NSManagedObjectID
    @Namespace private var ns
    func body(content: Content) -> some View {
        content
            .matchedTransitionSource(id: id, in: ns)
            .onAppear { PeopleZoom.namespace = ns }
    }
}

extension View {
    /// Zooms into the person's detail page when tapped.
    func personZoomSource(_ person: Person) -> some View { modifier(HomePersonZoom(id: person.objectID)) }
}
