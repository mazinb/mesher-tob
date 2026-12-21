import WidgetKit
import SwiftUI

// Hermes complication: the watch app's one-word status at a glance. The provider
// is a dumb reader — the app writes a `WatchWidgetSnapshot` into the shared
// defaults and calls WidgetCenter.reloadAllTimelines on every state change; the
// timeline also self-refreshes so a stale relative time never sticks.

struct WatchStatusEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchWidgetSnapshot
}

struct WatchStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchStatusEntry {
        WatchStatusEntry(date: .now, snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchStatusEntry) -> Void) {
        completion(WatchStatusEntry(date: .now, snapshot: .load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchStatusEntry>) -> Void) {
        let entry = WatchStatusEntry(date: .now, snapshot: .load())
        let next = Calendar.current.date(byAdding: .minute, value: 30, to: entry.date) ?? entry.date
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct WatchStatusEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WatchStatusEntry

    private var status: String { entry.snapshot.status }
    private var listening: Bool { status == "rec" }

    var body: some View {
        content
            .containerBackground(.fill.quaternary, for: .widget)
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Image(systemName: "hare.fill")
                        .font(.caption2)
                    Text("Hermes")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text(status)
                    .font(.headline)
                    .foregroundStyle(listening ? Color.orange : .primary)
                Text(entry.snapshot.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        case .accessoryInline:
            Text("Hermes · \(status)")
        case .accessoryCircular, .accessoryCorner:
            VStack(spacing: 1) {
                Image(systemName: "hare.fill")
                    .font(.caption)
                    .foregroundStyle(listening ? Color.orange : .green)
                Text(status)
                    .font(.caption2)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
            }
        default:
            Text(status)
        }
    }
}

struct HermesWatchStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "HermesWatchStatus", provider: WatchStatusProvider()) { entry in
            WatchStatusEntryView(entry: entry)
        }
        .configurationDisplayName("Hermes status")
        .description("One-word Hermes status, live from the watch app.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

@main
struct HermesWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        HermesWatchStatusWidget()
    }
}
