import SwiftUI

/// Watch root: page through Talk / Quick task / Glance. Single state model
/// (`WatchStore`, seeded until S4): the WatchLink delegate writes the same store,
/// swapping seeded rows for live relay data.
///
/// `-screen <n>` launch argument pins the initial page — used by simulator
/// verification shots and handy when debugging a single surface.
struct RootView: View {
    @StateObject private var store = WatchStore()
    @State private var page = RootView.initialPage

    static var initialPage: Int {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-screen"), args.indices.contains(i + 1),
              let n = Int(args[i + 1]) else { return 0 }
        return n
    }

    var body: some View {
        TabView(selection: $page) {
            NavigationStack { TalkView().navigationTitle("Hermes") }
                .tag(0)
            NavigationStack { QuickCaptureView() }
                .tag(1)
            NavigationStack { GlanceView().navigationTitle("Today") }
                .tag(2)
        }
        .environmentObject(store)
    }
}
