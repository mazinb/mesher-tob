import SwiftUI
import UIKit

/// Home: the whole screen is the record control — tap once to start, tap again to
/// stop; while the mic is live the avatar rings and the status word flips to `rec`.
/// The avatar itself is the bot picker: one tap cycles the roster the phone
/// relayed (no list, no keyboard); the name under the status word shows who's up.
/// There is no separate mic button — on small watches it crowded the layout.
struct HomeView: View {
    @EnvironmentObject var store: WatchStore
    @State private var pulse = false

    var body: some View {
        ZStack {
            // Full-bleed tap target: PTT anywhere that isn't the avatar button.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { store.toggleRecording() }
            VStack(spacing: 10) {
                botAvatar
                // The word + name are display-only: taps on them fall through to
                // the full-screen gesture below.
                VStack(spacing: 10) {
                    Text(store.statusWord)
                        .font(.system(.title3, design: .rounded).weight(.semibold))
                        .foregroundStyle(store.recording ? Color.orange : .primary)
                        .contentTransition(.numericText())
                        .animation(.easeInOut(duration: 0.2), value: store.statusWord)
                    botLabel
                }
                .allowsHitTesting(false)
            }
            .padding(.horizontal, 6)
        }
        .onAppear { if store.recording { pulse = true } }
        .onChange(of: store.recording) { _, on in pulse = on }
    }

    /// The selected bot's face, or the Hermes mark before any roster arrives.
    /// Tap = next bot; the chevrons only appear once there's a choice.
    private var botAvatar: some View {
        Button {
            store.cycleBot()
        } label: {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [.green, .mint],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 104, height: 104)
                avatarImage
                    .frame(width: 96, height: 96)
                    .clipShape(Circle())
                liveRing
            }
            .scaleEffect(store.recording ? 1.06 : 1.0)
        }
        .buttonStyle(.plain)
        .animation(.spring(duration: 0.4), value: store.recording)
    }

    @ViewBuilder
    private var avatarImage: some View {
        if let data = store.selectedBot?.avatar, let img = UIImage(data: data) {
            Image(uiImage: img).resizable().scaledToFill()
        } else {
            // The Hermes mark: brand H on the house gradient.
            Text("H")
                .font(.system(size: 52, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
    }

    /// Who's on deck + the picker affordance, only when there is a choice.
    private var botLabel: some View {
        Group {
            if store.bots.count > 1 {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.caption2.weight(.semibold))
                    Text(store.selectedBot?.displayName ?? "Hermes")
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.secondary)
            } else if let name = store.selectedBot?.displayName {
                Text(name).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
    }

    /// Expanding ring: only visible while recording, so "am I being heard?" is
    /// answerable at a glance — the rec/stop indicator lives here, not in a
    /// separate button.
    private var liveRing: some View {
        Circle()
            .stroke(.orange, lineWidth: 4)
            .frame(width: 104, height: 104)
            .scaleEffect(pulse ? 1.28 : 1.02)
            .opacity(store.recording ? 0.85 : 0)
            .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
    }
}
