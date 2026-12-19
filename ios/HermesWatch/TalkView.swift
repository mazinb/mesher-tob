import SwiftUI

/// Push-to-talk + live transcript + agent reply. Hold the mic to record (S4 captures
/// real audio and relays it); the transcript panel becomes the reply panel when the
/// agent answers, per docs/watch-companion-architecture.md §2.
struct TalkView: View {
    @Environment(WatchState.self) private var state
    @State private var held = false

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                pttsButton
                transcriptPanel
                if state.pendingReply {
                    HStack(spacing: 6) {
                        ProgressView()
                        Text("Hermes is on it")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var pttsButton: some View {
        // Push-to-talk: press-and-hold. `pressing:` drives record start/stop; the
        // completion closure stays empty (minimumDuration .infinity never fires it).
        Image(systemName: state.isRecording ? "stop.circle.fill" : "mic.circle.fill")
            .font(.system(size: 56))
            .foregroundStyle(state.isRecording ? .orange : .green)
            .background {
                if state.isRecording {
                    Circle()
                        .stroke(.orange, lineWidth: 2)
                        .scaleEffect(1.15)
                        .opacity(0.6)
                        .animation(.easeInOut(duration: 0.8).repeatForever(), value: held)
                }
            }
            .onLongPressGesture(minimumDuration: .infinity, pressing: { pressing in
                guard pressing != held else { return }
                held = pressing
                if pressing {
                    state.isRecording = true
                    state.recordingSeconds = 0
                    state.transcript = nil
                    state.reply = nil
                    state.pendingReply = false
                } else if state.isRecording {
                    stopRecording()
                }
            }, perform: {})
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
                if state.isRecording { state.recordingSeconds += 1 }
            }
    }

    /// S4 sends the clip to the phone here; for now the release flips to the
    /// pending state so the full flow is visible in the UI.
    private func stopRecording() {
        state.isRecording = false
        state.transcript = "Hey Hermes, what's on today?"
        state.pendingReply = true
        state.reply = "3 open tasks, 1 plan running (S3 watch UI). Next: dentist 14:30."
    }

    private var transcriptPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(state.recordingSeconds > 0 && state.isRecording
                  ? "Recording \(state.recordingSeconds)s"
                  : (state.pendingReply ? "You said" : "Push to talk"),
                  systemImage: state.isRecording ? "waveform" : "text.bubble")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(state.transcriptLine)
                .font(.footnote)
            if let reply = state.reply {
                Divider()
                Text(reply)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.green)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Quick task capture: one field, one button; lands in today's list locally until
/// S5 relays task creation through the phone.
struct QuickCaptureView: View {
    @Environment(WatchState.self) private var state
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 8) {
            TextField("Remind me to…", text: $draft)
                .focused($focused)
            Button {
                let title = draft.trimmingCharacters(in: .whitespaces)
                guard !title.isEmpty else { return }
                state.tasks.insert(.init(id: UUID().uuidString, title: title, done: false), at: 0)
                draft = ""
                focused = false
            } label: {
                Label("Add task", systemImage: "plus.circle.fill")
            }
        }
        .navigationTitle("Quick task")
    }
}

/// Glance: today's tasks + pinned-plan checklist, the watch rendering of
/// `WatchGlanceSnapshot` (stale-but-present by design).
struct GlanceView: View {
    @Environment(WatchState.self) private var state

    var body: some View {
        List {
            Section("Today") {
                if state.tasks.isEmpty {
                    Text("Nothing yet — capture one.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(state.tasks) { task in
                    Button {
                        if let i = state.tasks.firstIndex(where: { $0.id == task.id }) {
                            state.tasks[i].done.toggle()
                        }
                    } label: {
                        HStack {
                            Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(task.done ? .green : .secondary)
                            Text(task.title)
                                .strikethrough(task.done)
                                .font(.footnote)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            ForEach(state.plans) { plan in
                Section(plan.title) {
                    ForEach(plan.steps) { step in
                        HStack(spacing: 6) {
                            Circle().fill(statusColor(step.status)).frame(width: 7, height: 7)
                            Text("\(step.id) \(step.title)")
                                .font(.caption2)
                            Spacer()
                        }
                    }
                }
            }
        }
    }

    private func statusColor(_ raw: String) -> Color {
        guard let status = PlanStepStatus(rawValue: raw) else { return .gray }
        switch status {
        case .done: return .green
        case .running: return .blue
        case .needsApproval: return .orange
        case .blocked: return .red
        case .todo, .skipped: return .gray
        }
    }
}
