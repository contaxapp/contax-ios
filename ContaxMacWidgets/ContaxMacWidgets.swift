import SwiftUI
import WidgetKit
// Placeholder — replaced by macOS widgets.
@main struct ContaxMacWidgetsBundle: WidgetBundle { var body: some Widget { MacPlaceholderWidget() } }
struct MacPlaceholderWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "mac.placeholder", provider: P()) { _ in Text("Contax").containerBackground(.fill, for: .widget) }
    }
    struct E: TimelineEntry { let date: Date }
    struct P: TimelineProvider {
        func placeholder(in context: Context) -> E { E(date: .now) }
        func getSnapshot(in context: Context, completion: @escaping (E) -> Void) { completion(E(date: .now)) }
        func getTimeline(in context: Context, completion: @escaping (Timeline<E>) -> Void) { completion(Timeline(entries: [E(date: .now)], policy: .never)) }
    }
}
