import SwiftUI

/// Read-only log of watch conversations — what you said, which bot answered —
/// newest first. The watch never edits text (no keyboard on this surface by
/// design); corrections and longer threads live in the phone app's chats.
/// The footer is the only place failure detail lives: the home screen carries
/// the one-word state, this page explains it.
struct TranscriptView: View {
    @EnvironmentObject var store: WatchStore

    var body: some View {
        Group {
            if store.history.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(store.history) { turn in
                        row(turn)
                    }
                }
                .listStyle(.plain)
            }
        }
        .safeAreaInset(edge: .bottom) { footer }
    }

    /// Status detail: the last mic/relay issue and the phone-link state. Empty
    /// while healthy, so it never crowds the transcript.
    private var footer: some View {
        Group {
            if store.micIssue != nil || store.linkState != "activated" || !store.phoneReachable {
                VStack(alignment: .leading, spacing: 3) {
                    if let issue = store.micIssue {
                        Label(issue, systemImage: "exclamationmark.bubble")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    if store.linkState != "activated" || !store.phoneReachable {
                        Label(store.linkState == "activated" ? "phone out of reach" : store.linkState,
                              systemImage: "iphone.slash")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.25))
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Text("No conversations yet")
                .font(.headline)
            Text("Tap the avatar on the home screen, talk, and the answer lands here.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ turn: WatchStore.Turn) -> some View {
        // No icons on the Hermes reply: bare text at full width, the byline
        // naming the bot. The "You" row keeps its person mark so the two
        // sides stay distinguishable at a glance.
        Group {
            if turn.mine {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "person.fill")
                        .font(.caption2)
                        .frame(width: 20, height: 20)
                        .foregroundStyle(.secondary)
                        .clipShape(Circle())
                        .background(.quaternary, in: Circle())
                    textColumn(turn)
                }
            } else {
                textColumn(turn)
            }
        }
        .padding(.vertical, 2)
    }

    private func textColumn(_ turn: WatchStore.Turn) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(turn.mine ? "You" : (turn.botName ?? "Hermes"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(turn.mine ? Color.secondary : .green)
                Spacer()
                Text(turn.at, style: .time) // device timezone, per UI law
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(turn.text).font(.footnote)
        }
    }
}
