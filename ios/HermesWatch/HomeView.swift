import SwiftUI

/// Home: avatar + one-word status. The WHOLE screen is the record control —
/// tap once to start, tap again to stop; while the mic is live the avatar rings
/// and the status word flips to `rec`. The round button at the bottom is the same
/// `store.toggleRecording()` flow in a conventional shape, for discoverability.
struct HomeView: View {
    @EnvironmentObject var store: WatchStore
    @State private var pulse = false

    var body: some View {
        VStack(spacing: 12) {
            tappable
            recordButton
        }
        .padding(.horizontal, 6)
        .onAppear { if store.recording { pulse = true } }
        .onChange(of: store.recording) { _, on in pulse = on }
    }

    // Avatar + status + caption: one big hit target filling the page.
    private var tappable: some View {
        VStack(spacing: 10) {
            avatar
            Text(store.statusWord)
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .foregroundStyle(store.recording ? Color.orange : .primary)
                .contentTransition(.numericText())
                .animation(.easeInOut(duration: 0.2), value: store.statusWord)
            caption
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { store.toggleRecording() }
    }

    private var avatar: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [.green, .mint],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 104, height: 104)
                .scaleEffect(store.recording ? 1.06 : 1.0)
            Image(systemName: "hare.fill")
                .font(.system(size: 46))
                .foregroundStyle(.white)
            liveRing
        }
        .animation(.spring(duration: 0.4), value: store.recording)
    }

    /// Expanding ring: only visible while recording, so "am I being heard?" is
    /// answerable at a glance.
    private var liveRing: some View {
        Circle()
            .stroke(.orange, lineWidth: 4)
            .frame(width: 104, height: 104)
            .scaleEffect(pulse ? 1.28 : 1.02)
            .opacity(store.recording ? 0.85 : 0)
            .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
    }

    private var caption: some View {
        Group {
            if let issue = store.micIssue {
                Text(issue)
            } else if store.recording {
                Text("Listening… \(store.seconds)s")
            } else if store.waitingForReply {
                Text("Hermes is on it…")
            } else {
                Text("Tap to talk")
            }
        }
        .font(.footnote)
        .foregroundStyle(store.micIssue == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
        .multilineTextAlignment(.center)
        .animation(.easeInOut(duration: 0.2), value: store.micIssue)
    }

    private var recordButton: some View {
        Button {
            store.toggleRecording()
        } label: {
            Image(systemName: store.recording ? "stop.circle.fill" : "mic.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(store.recording ? Color.orange : .green)
        }
        .buttonStyle(.plain)
    }
}
