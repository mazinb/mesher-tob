import SwiftUI
import UIKit

/// Home: the avatar IS the screen. The selected bot's face fills the display
/// edge to edge — no card, no chrome; the one-word status floats near the
/// bottom as bare text over a legibility scrim.
///
/// Tap anywhere (the avatar included) toggles the mic; while recording the
/// orange ring pulses around the screen edge. The name row is the only bot
/// switcher: tap it to arm switch-mode, then swipe left/right or tap a
/// chevron — the face crossfades to the next bot and the pick persists
/// (WatchStore writes UserDefaults). The gesture lives on the name row only,
/// so it never fights the vertical Home/Transcript pager.
struct HomeView: View {
    @EnvironmentObject var store: WatchStore
    @State private var pulse = false
    @State private var switchArmed = false

    var body: some View {
        ZStack {
            // Belt-and-braces full-screen record target.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { store.toggleRecording() }
            avatarHero
                .id(store.selectedBot?.name) // identity change = crossfade
                .transition(.opacity)
                .onTapGesture { store.toggleRecording() } // the face itself toggles too
            // Legibility scrim for the bottom overlay; never a card behind the
            // status word — just a fade into the watch bezel.
            LinearGradient(colors: [.clear, .black.opacity(0.55)],
                           startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)
            liveRing
            VStack(spacing: 10) {
                Spacer()
                Text(store.statusWord)
                    .font(.system(.footnote, design: .rounded).weight(.semibold))
                    .foregroundStyle(store.recording ? Color.orange : .white.opacity(0.92))
                    .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                    .contentTransition(.numericText())
                    .animation(.easeInOut(duration: 0.2), value: store.statusWord)
                    .allowsHitTesting(false)
                nameRow
            }
            .padding(.bottom, 4)
        }
        .animation(.easeInOut(duration: 0.35), value: store.selectedBot?.name)
        .onAppear { if store.recording { pulse = true } }
        .onChange(of: store.recording) { _, on in pulse = on }
    }

    // MARK: hero

    /// The selected bot's face, full bleed; the Hermes mark on the house
    /// gradient before any roster arrives.
    @ViewBuilder
    private var avatarHero: some View {
        if let data = store.selectedBot?.avatar, let img = UIImage(data: data) {
            GeometryReader { geo in
                Image(uiImage: img)
                    .resizable().scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .onTapGesture { store.toggleRecording() }
            }
        } else {
            ZStack {
                LinearGradient(colors: [.green, .mint],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Text("H")
                    .font(.system(size: 96, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
            .onTapGesture { store.toggleRecording() }
        }
    }

    /// Recording pulse: the ring now traces the screen edge — the avatar is the
    /// screen, so the ring frames the whole bot. Only visible while recording.
    private var liveRing: some View {
        Circle()
            .stroke(.orange, lineWidth: 5)
            .padding(4)
            .scaleEffect(pulse ? 1.03 : 0.97)
            .opacity(store.recording ? 0.85 : 0)
            .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
            .allowsHitTesting(false)
    }

    // MARK: name row = the bot switcher

    /// Who's on deck. Tap = arm/disarm switch-mode; while armed the chevrons
    /// appear and a horizontal drag pages the roster. Scoped to this row so the
    /// vertical pager keeps the rest of the screen.
    private var nameRow: some View {
        HStack(spacing: 6) {
            if switchArmed, store.bots.count > 1 {
                chevron("chevron.left") { store.stepBot(-1) }
            }
            Text(store.selectedBot?.displayName ?? "Hermes")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
            if switchArmed, store.bots.count > 1 {
                chevron("chevron.right") { store.stepBot(1) }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background {
            if switchArmed, store.bots.count > 1 {
                Capsule().fill(.black.opacity(0.35))
            }
        }
        .contentShape(Capsule())
        .onTapGesture {
            guard store.bots.count > 1 else { return }
            withAnimation(.easeInOut(duration: 0.2)) { switchArmed.toggle() }
        }
        .gesture(switchDrag)
    }

    private func chevron(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(4)
        }
        .buttonStyle(.plain)
    }

    /// Horizontal-only, ended-only, and armed-only: by the time it fires, a
    /// vertical drag has already gone to the pager, so the two never duel.
    private var switchDrag: some Gesture {
        DragGesture(minimumDistance: 18)
            .onEnded { value in
                guard switchArmed, store.bots.count > 1,
                      abs(value.translation.width) > abs(value.translation.height) else { return }
                store.stepBot(value.translation.width < 0 ? 1 : -1)
            }
    }
}
