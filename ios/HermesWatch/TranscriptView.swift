import SwiftUI

/// Read-only log of watch conversations — what you said, what Hermes answered —
/// newest first. The watch never edits text (no keyboard on this surface by
/// design); corrections and longer threads live in the phone app's chats.
struct TranscriptView: View {
    @EnvironmentObject var store: WatchStore

    var body: some View {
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

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "hare.fill")
                .font(.system(size: 36))
                .foregroundStyle(.green)
            Text("No conversations yet")
                .font(.headline)
            Text("Tap the hare on the home screen, talk, and Hermes answers here.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ turn: WatchStore.Turn) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: turn.mine ? "person.fill" : "hare.fill")
                .font(.caption2)
                .foregroundStyle(turn.mine ? AnyShapeStyle(.secondary) : AnyShapeStyle(.green))
                .padding(5)
                .background(.quaternary, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(turn.mine ? "You" : "Hermes")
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
        .padding(.vertical, 2)
    }
}
