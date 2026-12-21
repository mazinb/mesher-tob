import SwiftUI

/// Watch root: Home (tap anywhere to talk) / Talk / Transcript. One state object
/// (`WatchStore`); the WatchLink delegate writes the same store the views read.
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
            HomeView().tag(0)
            NavigationStack { TalkView().navigationTitle("Talk") }.tag(1)
            NavigationStack { TranscriptView().navigationTitle("Transcript") }.tag(2)
            NavigationStack { GlanceView().navigationTitle("Tasks") }.tag(3)
        }
        .environmentObject(store)
    }
}
