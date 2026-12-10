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

    var body: some View {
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
                        Image(systemName: voice.isListening ? "mic.fill" : "mic")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(voice.isListening ? Theme.onPrimary : Theme.textPrimary)
                            .frame(width: 36, height: 36)
                            .background(voice.isListening ? Theme.textPrimary : Color.clear, in: Circle())
                            .overlay(Circle().stroke(Theme.strokeStrong))
                    }
                    .accessibilityLabel(voice.isListening ? "Stop dictation" : "Dictate")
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
                } else if draftEmpty && !voice.isListening {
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
                        if voice.isListening { voice.stopListening() }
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
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(Theme.stroke))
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
