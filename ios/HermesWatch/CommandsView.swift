import SwiftUI

/// Third watch screen: slash-command buttons. Each tap sends the command text
/// to the gateway as a user turn (WatchStore.sendCommand — direct socket when
/// it can, phone relay otherwise); the reply lands on the Transcript screen
/// like a normal turn. Buttons are full-width rows, disabled while a turn is
/// in flight so a double-tap can never double-submit.
///
/// /goal stands in for /plan: the gateway's /plan WRITES a plan file from the
/// conversation — it cannot show the current pinned plan. Bare /goal reports
/// the standing goal Hermes is working on, the closest supported equivalent.
struct CommandsView: View {
    @EnvironmentObject var store: WatchStore

    private struct Command: Identifiable {
        let id: String       // the literal text sent to the gateway
        let detail: String
    }

    private let commands: [Command] = [
        Command(id: "/status", detail: "Brain, session & health"),
        Command(id: "/new", detail: "Start a fresh conversation"),
        Command(id: "/restart", detail: "Restart the gateway"),
        Command(id: "/goal", detail: "Current goal & plan"),
        Command(id: "/help", detail: "List available commands"),
    ]

    var body: some View {
        List {
            ForEach(commands) { cmd in
                Button {
                    store.sendCommand(cmd.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cmd.id)
                                .font(.headline)
                            Text(cmd.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if store.waitingForReply {
                            ProgressView()
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.waitingForReply)
            }
        }
        .listStyle(.plain)
    }
}
