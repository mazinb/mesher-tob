import SwiftUI

/// Watch root: page through Talk / Quick task / Glance. Injects the shared state;
/// S4 mounts the WatchRelayCenter and swaps seeded state for live relay data.
struct RootView: View {
    @State private var state = WatchState()

    var body: some View {
        TabView {
            NavigationStack { TalkView().navigationTitle("Hermes") }
            NavigationStack { QuickCaptureView() }
            NavigationStack { GlanceView().navigationTitle("Today") }
        }
        .environment(state)
    }
}
