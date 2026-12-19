import SwiftUI
import ActivityKit
import WidgetKit

@main struct Review: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ReviewAttributes.self) { context in
            VStack(alignment: .leading) {
                Label(context.attributes.name, systemImage: "person.wave.2")
                Text(context.isStale ? "Review in Air Agents" : context.state.summary).font(.title3).privacySensitive()
            }.padding().widgetURL(URL(string: "airagents://review/" + context.attributes.id))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) { Text(context.attributes.name) }
                DynamicIslandExpandedRegion(.bottom) { Text(context.state.summary).privacySensitive() }
            } compactLeading: { Image(systemName: "person.wave.2") }
            compactTrailing: { Text("?") }
            minimal: { Image(systemName: "person.wave.2") }
            .widgetURL(URL(string: "airagents://review/" + context.attributes.id))
        }
    }
}
