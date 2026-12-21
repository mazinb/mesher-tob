import SwiftUI

/// Big record control + the latest exchange. Same single recorder flow as Home
/// (`store.toggleRecording()` — tap to start, tap to stop); the full log lives on
/// the Transcript page. The old long-press gesture is gone: on device it fought
/// the system's press-and-hold (Siri) and double-fired.
struct TalkView: View {
    @EnvironmentObject var store: WatchStore

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                recordControl
                if let issue = store.micIssue {
                    Label(issue, systemImage: "exclamationmark.bubble")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if store.waitingForReply {
                    HStack(spacing: 6) {
                        ProgressView()
                        Text("Hermes is on it")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if !store.transcript.isEmpty {
                    panel("You said", store.transcript)
                }
                if !store.reply.isEmpty {
                    panel("Hermes", store.reply)
                }
            }
        }
    }

    private var recordControl: some View {
        Button {
            store.toggleRecording()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: store.recording ? "stop.circle.fill" : "mic.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(store.recording ? Color.orange : .green)
                Text(store.recording ? "Listening… \(store.seconds)s" : "Tap to talk")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func panel(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Circle().fill(Color.secondary).frame(width: 6, height: 6)
                Text(title).font(.caption2).foregroundStyle(.secondary)
            }
            Text(text).font(.footnote)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}
