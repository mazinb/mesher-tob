import SwiftUI
import UIKit

/// Home: the avatar is the hero, sized to stay FULLY visible with margin — the
/// early full-bleed fill cropped the top and bottom of the face on the small
/// watch. It floats centered on a quiet near-black field; the one-word status
/// floats near the bottom as bare text over a legibility scrim.
///
/// Tap anywhere (the avatar included) toggles the mic; while recording, orange
/// rings EMANATE from behind the avatar and expand outward past it — the avatar
/// itself reads as pulsing while listening. The name row is the only bot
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
            // Quiet field behind the floating avatar.
            LinearGradient(colors: [Color(red: 0.07, green: 0.10, blue: 0.08), .black],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            hero
                .id(store.selectedBot?.name) // identity change = crossfade
                .transition(.opacity)
            // Legibility scrim for the bottom overlay; never a card behind the
            // status word — just a fade into the watch bezel.
            LinearGradient(colors: [.clear, .black.opacity(0.55)],
                           startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)
            VStack(spacing: 16) {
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

    // MARK: hero (avatar + emanating pulse rings, sharing one center)

    /// The avatar circle centered and sized to the shorter screen axis minus a
    /// fixed margin — never clipped, never under the bottom status row — with
    /// the record rings radiating from behind it while recording.
    @ViewBuilder
    private var hero: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height) * 0.82
            ZStack {
                pulseRings(side: side)
                avatarCircle(side: side)
            }
            // Nudge up so the (now larger) avatar sits centred in the
            // space above the status/name row, clear of the bottom overlay.
            .frame(width: geo.size.width, height: geo.size.height)
            .offset(y: -18)
            .contentShape(Rectangle())
            .onTapGesture { store.toggleRecording() } // the face itself toggles too
        }
    }

    /// The selected bot's face, whole and round; the Hermes mark on the house
    /// gradient before any roster arrives.
    @ViewBuilder
    private func avatarCircle(side: CGFloat) -> some View {
        if let bot = store.selectedBot, let data = store.avatarData(for: bot), let img = UIImage(data: data) {
            Image(uiImage: img)
                .resizable().interpolation(.medium).scaledToFill()
                .frame(width: side, height: side)
                .clipShape(Circle())
        } else {
            // The Hermes mark on black — same identity as the app icon. The old
            // green->mint placeholder read as "some green thing" whenever the
            // roster face hadn't arrived yet.
            ZStack {
                Color.black
                if let mark = UIImage(named: "HermesMark") {
                    Image(uiImage: mark)
                        .resizable().scaledToFill()
                        .frame(width: side, height: side)
                        .clipShape(Circle())
                } else {
                    Text("H")
                        .font(.system(size: side * 0.55, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: side, height: side)
            .clipShape(Circle())
        }
    }

    /// Recording pulse: rings born just behind the avatar's edge, expanding
    /// outward past it and fading — repeating for as long as the mic is live.
    /// Two staggered radii so the emission reads as continuous, not blinking.
    private func pulseRings(side: CGFloat) -> some View {
        ZStack {
            ring(side: side, period: 1.4, delay: 0)
            ring(side: side, period: 1.9, delay: 0.5)
        }
        .opacity(store.recording ? 1 : 0)
        .allowsHitTesting(false)
    }

    private func ring(side: CGFloat, period: Double, delay: Double) -> some View {
        Circle()
            .stroke(.orange, lineWidth: 4)
            .frame(width: side, height: side)
            .scaleEffect(pulse ? 1.55 : 0.92)
            .opacity(pulse ? 0 : 0.65)
            // Non-reversing repeat: each cycle is born at the avatar's edge,
            // swells past it, fades, and the next ring follows.
            .animation(.easeOut(duration: period).repeatForever(autoreverses: false).delay(delay),
                       value: pulse)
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
