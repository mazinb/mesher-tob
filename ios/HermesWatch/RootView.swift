import SwiftUI

/// Watch root: three surfaces — Home (avatar + one-word status, tap anywhere
/// to talk), Transcript (read-only) and Commands (slash-command buttons).
/// Everything else lives on the phone.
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
        return min(max(n, 0), 2)
    }

    var body: some View {
        TabView(selection: $page) {
            HomeView().tag(0)
            NavigationStack { TranscriptView().navigationTitle("Transcript") }.tag(1)
            NavigationStack { CommandsView().navigationTitle("Commands") }.tag(2)
        }
        .environmentObject(store)
    }
}
