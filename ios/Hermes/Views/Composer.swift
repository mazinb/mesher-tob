import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// Grok-style floating composer: a rounded graphite card with the text field
/// on top and a row of round controls underneath.
struct Composer: View {
    @Bindable var chat: BotChat
    @FocusState.Binding var focused: Bool
    var onModelTap: () -> Void = {}
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var fileError: String?
    @State private var voice = Voice.shared

    private var draftEmpty: Bool { chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chat.attachments.isEmpty }

    /// Teammates this bot can message (`message_agent` is only offered in a bot's main chat).
    private var teammates: [MentionCandidate] {
        guard !chat.isSideChat, let m = chat.machine else { return [] }
        return m.bots.filter { $0.name != chat.bot.name }.map {
            // Hermes names the machine's default bot "hermes" when it messages it.
            MentionCandidate(handle: $0.isDefault ? "hermes" : $0.name, title: $0.displayName, bot: $0)
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            MentionSuggestionList(draft: $chat.draft, candidates: teammates)
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !chat.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(chat.attachments) { a in
                            AttachmentChip(attachment: a) { chat.attachments.removeAll { $0.id == a.id } }
                        }
                    }
                }
            }

            if let ctx = chat.flowContext {
                FlowContextChip(card: ctx) { chat.flowContext = nil }
            }

            if !chat.queuedMessages.isEmpty {
                QueuedList(chat: chat)
            }

            TextField("Message \(chat.bot.displayName)", text: $chat.draft, axis: .vertical)
                .lineLimit(1...8)
                .font(.body)
                .foregroundStyle(Theme.textPrimary)
                .tint(Theme.textPrimary)
                .focused($focused)
                .padding(.horizontal, 4)
                .padding(.top, 4)

            HStack(spacing: 8) {
                Menu {
                    Button { showPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
                    Button { showFiles = true } label: { Label("Files", systemImage: "folder") }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 36, height: 36)
                        .overlay(Circle().stroke(Theme.strokeStrong))
                }
                .accessibilityLabel("Attach photos or files")

                Button(action: onModelTap) {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill").font(.system(size: 11, weight: .bold))
                        Text(shortName(chat.modelLabel)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .overlay(Capsule().stroke(Theme.strokeStrong))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Model \(chat.modelLabel). Change model")

                Spacer(minLength: 0)

                if !chat.isStreaming {
                    Button { Task { await chat.toggleDictation() } } label: {
                        Image(systemName: (voice.isListening || voice.isStarting) ? "mic.fill" : "mic")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle((voice.isListening || voice.isStarting) ? Theme.onPrimary : Theme.textPrimary)
                            .frame(width: 36, height: 36)
                            .background((voice.isListening || voice.isStarting) ? Theme.textPrimary : Color.clear, in: Circle())
                            .overlay(Circle().stroke(Theme.strokeStrong))
                    }
                    .accessibilityLabel((voice.isListening || voice.isStarting) ? "Stop dictation" : "Dictate")
                }

                // Mid-reply: nothing typed → Stop (or "Send now" if messages are queued);
                // something typed → Send, which queues it for when the reply ends.
                if draftEmpty && !chat.queuedMessages.isEmpty {
                    Button { Task { await chat.sendQueuedNow() } } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold))
                            Text("Send now").font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(Theme.onPrimary)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(Theme.textPrimary, in: Capsule())
                    }
                    .accessibilityLabel(chat.isStreaming ? "Stop this reply and send the queued messages now" : "Send queued messages now")
                } else if chat.isStreaming && draftEmpty {
                    Button { Task { await chat.stop() } } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Theme.onPrimary)
                            .frame(width: 36, height: 36)
                            .background(Theme.textPrimary, in: Circle())
                    }
                    .accessibilityLabel("Stop")
                } else if draftEmpty && !voice.isListening && !voice.isStarting {
                    Button { Task { await chat.toggleConversation() } } label: {
                        Image(systemName: "waveform")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(Theme.onPrimary)
                            .frame(width: 36, height: 36)
                            .background(Theme.textPrimary, in: Circle())
                    }
                    .accessibilityLabel("Start voice conversation")
                } else {
                    Button {
                        if voice.isListening || voice.isStarting { voice.stopListening() }
                        Task { await chat.send() }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(chat.canSend ? Theme.onPrimary : Theme.textTertiary)
                            .frame(width: 36, height: 36)
                            .background(chat.canSend ? Theme.textPrimary : Theme.surfaceRaised, in: Circle())
                    }
                    .disabled(!chat.canSend)
                    .accessibilityLabel(chat.isStreaming ? "Queue message" : "Send")
                }
            }
        }
        .padding(12)
        .floatingSurface(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .animation(.snappy, value: chat.isStreaming)
        .animation(.snappy, value: chat.attachments.count)
        .animation(.snappy, value: chat.queuedMessages.count)
        .onChange(of: chat.draft) { _, _ in updateTypingMidTurn() }
        .onChange(of: chat.isStreaming) { _, _ in updateTypingMidTurn() }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 4, matching: .images)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls { addFile(url) }
        }
        .alert("Can't attach", isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(fileError ?? "") }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                for (i, item) in items.enumerated() {
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let img = UIImage(data: data),
                          let jpeg = img.jpegData(compressionQuality: 0.85) else { continue }
                    chat.attachments.append(PendingAttachment(
                        filename: "photo-\(Int(Date().timeIntervalSince1970))-\(i).jpg", data: jpeg))
                }
                photoItems = []
            }
        }
    }

    /// Reads a picked file (Files app, iCloud Drive, other apps' providers) into an attachment.
    private func addFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { fileError = "Couldn't read \(url.lastPathComponent)."; return }
        guard data.count <= 25 * 1024 * 1024 else { fileError = "\(url.lastPathComponent) is over 25 MB."; return }
        let type = UTType(filenameExtension: url.pathExtension)
        var mime = type?.preferredMIMEType ?? "application/octet-stream"
        // Photos picked from Files still go to the model as images (re-encoded as JPEG).
        if type?.conforms(to: .image) == true, let img = UIImage(data: data), let jpeg = img.jpegData(compressionQuality: 0.85) {
            chat.attachments.append(PendingAttachment(filename: url.deletingPathExtension().lastPathComponent + ".jpg", data: jpeg))
            return
        }
        if mime.hasPrefix("image/") { mime = "application/octet-stream" }
        chat.attachments.append(PendingAttachment(filename: url.lastPathComponent, data: data, mime: mime))
    }

    /// Flips only on start/stop of mid-reply typing, so the transcript doesn't redraw per keystroke.
    private func updateTypingMidTurn() {
        let typing = chat.isStreaming && !chat.draft.isEmpty
        if chat.typingMidTurn != typing { chat.typingMidTurn = typing }
    }

    private func shortName(_ s: String) -> String {
        let last = s.split(separator: "/").last.map(String.init) ?? s
        return last.count > 22 ? String(last.prefix(20)) + "…" : last
    }
}

/// Messages waiting to go out after the current reply; each can be removed before it's sent.
private struct QueuedList: View {
    let chat: BotChat

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(chat.isStreaming ? "Queued · sends when this reply ends" : "Queued")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.textTertiary)
            ForEach(chat.queuedMessages) { q in
                HStack(spacing: 8) {
                    Image(systemName: "clock").font(.caption)
                    Text(q.preview).font(.subheadline).lineLimit(1)
                    Spacer(minLength: 0)
                    if chat.isStreaming && q.attachments.isEmpty {
                        Button { Task { await chat.steerQueued(q.id) } } label: {
                            Label("Steer", systemImage: "arrow.turn.down.right")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Theme.surface, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Steer this message into the current reply")
                    }
                    Button { chat.removeQueued(q.id) } label: {
                        Image(systemName: "xmark").font(.caption2.weight(.bold))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove queued message")
                }
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Theme.surfaceRaised.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }
}

private struct AttachmentChip: View {
    let attachment: PendingAttachment
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let img = attachment.thumbnail {
                Image(uiImage: img).resizable().scaledToFill()
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: "doc.fill").foregroundStyle(Theme.textSecondary).frame(width: 24, height: 32)
                VStack(alignment: .leading, spacing: 0) {
                    Text(attachment.filename).font(.caption.weight(.medium)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.data.count), countStyle: .file))
                        .font(.caption2).foregroundStyle(Theme.textTertiary)
                }
                .frame(maxWidth: 140, alignment: .leading)
            }
            Button(action: onRemove) {
                Image(systemName: "xmark").font(.caption2.weight(.bold))
            }
            .accessibilityLabel("Remove \(attachment.filename)")
        }
        .foregroundStyle(Theme.textSecondary)
        .padding(6)
        .background(Theme.surfaceRaised.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// The flow-editor handoff card: what Hermes is about to edit, at a glance -
/// name, one chip per step, mailboxes, enabled state. The JSON never shows here.
private struct FlowContextChip: View {
    let card: FlowContextCard
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: cardKindIcon)
                    .font(.caption).foregroundStyle(Color.accentColor)
                Text(card.name).font(.footnote.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer(minLength: 8)
                if card.kind == .flow {
                    Text(card.enabled ? "On" : "Off")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(card.enabled ? Theme.success : Theme.textTertiary)
                }
                Button(action: onRemove) {
                    Image(systemName: "xmark").font(.caption2.weight(.bold))
                }
                .foregroundStyle(Theme.textSecondary)
                .accessibilityLabel("Remove context")
            }
            if card.kind == .flow {
                if !card.steps.isEmpty {
                    FlowLayoutCompat(items: card.steps)
                }
                Text(subtitle).font(.caption2).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceRaised.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var cardKindIcon: String {
        switch card.kind {
        case .vault: return "lock.open"
        case .brief: return "sparkles"
        case .flow: return "flowchart"
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if let w = card.watch, !w.isEmpty { parts.append("watch \(w)") }
        if let r = card.reply, !r.isEmpty { parts.append("reply \(r)") }
        return parts.isEmpty ? "No mailboxes set" : parts.joined(separator: " · ")
    }
}

/// Simple wrapping row for the step chips (flowchart-style context, like the plan bar).
private struct FlowLayoutCompat: View {
    let items: [String]

    var body: some View {
        // Flow layouts need iOS 16+ layout protocol extras; a wrapping HStack via
        // flexible widths keeps it dependency-free and line-limited.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, step in
                    Text(step)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.surface, in: Capsule())
                        .lineLimit(1)
                }
            }
        }
    }
}


// MARK: - @mentions

struct MentionCandidate: Identifiable {
    var id: String { handle }
    let handle: String
    let title: String
    let bot: Bot?
}

/// Suggestions shown while the last word being typed starts with "@"; tapping one fills in its handle.
struct MentionSuggestionList: View {
    @Binding var draft: String
    let candidates: [MentionCandidate]

    private var query: String? {
        guard let last = draft.split(separator: " ", omittingEmptySubsequences: false).last,
              last.hasPrefix("@"), !last.contains("\n") else { return nil }
        return String(last.dropFirst()).lowercased()
    }

    private var shown: [MentionCandidate] {
        guard let q = query, !candidates.isEmpty else { return [] }
        let out = candidates.filter { c in
            let t = c.title.lowercased()
            return q.isEmpty || c.handle.lowercased().hasPrefix(q) || t.hasPrefix(q) || t.contains(" " + q)
        }
        // Already typed exactly: nothing left to suggest.
        if out.count == 1, out[0].handle.lowercased() == q { return [] }
        return out
    }

    var body: some View {
        let list = shown
        Group {
            if !list.isEmpty {
                VStack(spacing: 0) {
                    ForEach(list) { c in
                        Button { pick(c) } label: {
                            HStack(spacing: 10) {
                                if let b = c.bot { BotAvatar(bot: b, size: 28) }
                                else {
                                    Image(systemName: "person.3.fill").font(.system(size: 12))
                                        .foregroundStyle(Theme.textSecondary)
                                        .frame(width: 28, height: 28).background(Theme.surfaceRaised, in: Circle())
                                }
                                Text(c.title).foregroundStyle(Theme.textPrimary)
                                Text("@" + c.handle).font(.caption).foregroundStyle(Theme.textTertiary)
                                Spacer()
                            }
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.stroke))
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: list.map(\.id))
    }

    private func pick(_ c: MentionCandidate) {
        var words = draft.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        if !words.isEmpty { words.removeLast() }
        words.append("@" + c.handle)
        draft = words.joined(separator: " ") + " "
        Haptics.tap()
    }
}
