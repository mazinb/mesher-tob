import SwiftUI
import UIKit

// Files the agent points at in a reply: images inline, other files as a card that opens a preview.
// Telegram gets these because the gateway uploads `MEDIA:` files there; Hermes Desktop renders the
// same paths by reading them from the machine (`GET /api/fs/read-data-url`). This does what Desktop does.

enum MediaRefs {
    static let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp"]
    static let fileExts: Set<String> = imageExts.union([
        "pdf", "csv", "tsv", "txt", "md", "json", "html", "xlsx", "xls", "docx", "doc", "pptx", "ppt",
        "key", "pages", "numbers", "zip", "mp3", "m4a", "wav", "ogg", "mp4", "mov", "webm", "svg",
    ])

    /// `MEDIA:` tags hidden from the text, and every absolute file path the reply mentions
    /// (tags, markdown links and images, or bare paths), in order, without duplicates.
    static func extract(_ text: String) -> (text: String, paths: [String]) {
        var paths: [String] = []
        func add(_ raw: String) {
            var p = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t`\"'<>"))
            while let last = p.last, ".,;:!?)]}*_".contains(last) { p.removeLast() }
            if p.hasPrefix("file://") { p = String(p.dropFirst(7)).removingPercentEncoding ?? p }
            guard p.hasPrefix("/") || p.hasPrefix("~/"), fileExts.contains(ext(p)), !paths.contains(p) else { return }
            paths.append(p)
        }
        var shown = text
        // MEDIA:<path> directives are instructions, not prose: hide them, keep the file.
        let media = /(?m)[`"']?MEDIA:\s*([^\s`"']+)[`"']?/
        for m in text.matches(of: media) { add(String(m.1)) }
        shown = shown.replacing(media, with: "")
        // Markdown links and images to local files.
        for m in text.matches(of: /\]\((file:\/\/[^)\s]+|~?\/[^)\s]+)\)/) { add(String(m.1)) }
        // Bare paths in prose ("File: /home/me/.hermes/cache/chart.png").
        for m in text.matches(of: /(?:^|[\s(`"'])((?:~|\/)[^\s`"'()<>]*\/[^\s`"'()<>]+\.[A-Za-z0-9]{1,5})/) { add(String(m.1)) }
        return (shown.trimmingCharacters(in: .whitespacesAndNewlines), paths)
    }

    static func ext(_ path: String) -> String { (path as NSString).pathExtension.lowercased() }
    static func isImage(_ path: String) -> Bool { imageExts.contains(ext(path)) }
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
}

/// Reads files from the machine a chat belongs to. Set on the message list by the chat screen.
struct MediaSource {
    let machine: Machine
    let profile: String
    /// The chat's working folder, for tool paths that are relative.
    var cwd: String? = nil

    func data(_ path: String) async throws -> Data { try await machine.fileData(path: path, profile: profile) }

    func resolve(_ path: String) -> String { MarkdownArtifact.resolve(path, cwd: cwd) }
    func readText(_ path: String) async throws -> Machine.TextFile {
        try await machine.readText(path: resolve(path), profile: profile)
    }
    func writeText(_ path: String, _ text: String) async throws {
        try await machine.writeText(path: resolve(path), text: text, profile: profile)
    }
}

private struct MediaSourceKey: EnvironmentKey { static let defaultValue: MediaSource? = nil }
extension EnvironmentValues {
    var mediaSource: MediaSource? {
        get { self[MediaSourceKey.self] }
        set { self[MediaSourceKey.self] = newValue }
    }
}

/// The files a reply mentions, under its text.
struct MessageMedia: View {
    let paths: [String]
    @Environment(\.mediaSource) private var source

    var body: some View {
        if let source, !paths.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(paths, id: \.self) { p in
                    if MediaRefs.isImage(p) { InlineImage(path: p, source: source) }
                    else { FileCard(path: p, source: source) }
                }
            }
        }
    }
}

private struct InlineImage: View {
    let path: String
    let source: MediaSource
    @State private var image: UIImage?
    @State private var failed = false
    @State private var showFull = false

    var body: some View {
        Group {
            if let image {
                Button { showFull = true } label: {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 320, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Image \(MediaRefs.name(path))")
                .fullScreenCover(isPresented: $showFull) { ImageViewer(image: image, name: MediaRefs.name(path)) }
            } else if failed {
                FileCard(path: path, source: source)
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface)
                    .frame(height: 180)
                    .overlay(ProgressView().tint(Theme.textSecondary))
            }
        }
        .task(id: path) {
            guard image == nil else { return }
            if let d = try? await source.data(path), let img = UIImage(data: d) { image = img } else { failed = true }
        }
    }
}

private struct FileCard: View {
    let path: String
    let source: MediaSource
    @State private var busy = false
    @State private var error: String?
    @State private var previewURL: URL?
    @State private var showMarkdown = false

    var body: some View {
        Button {
            // Markdown opens in the app's own preview / editor; anything else goes to the share sheet.
            if MarkdownArtifact.isMarkdown(path) { showMarkdown = true } else { Task { await open() } }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title3).foregroundStyle(Theme.textSecondary).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(MediaRefs.name(path)).font(.subheadline.weight(.medium)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                    Text(error ?? "On the machine · tap to open").font(.caption)
                        .foregroundStyle(error == nil ? Theme.textTertiary : Theme.danger).lineLimit(2)
                }
                Spacer(minLength: 0)
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.down.circle").foregroundStyle(Theme.textSecondary) }
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .sheet(item: $previewURL) { url in ShareSheet(items: [url]) }
        .fullScreenCover(isPresented: $showMarkdown) { MarkdownArtifactView(path: path, source: source) }
    }

    private var icon: String {
        switch MediaRefs.ext(path) {
        case "pdf": return "doc.richtext"
        case "csv", "tsv", "xlsx", "xls", "numbers": return "tablecells"
        case "pptx", "ppt", "key": return "rectangle.on.rectangle"
        case "mp3", "m4a", "wav", "ogg": return "waveform"
        case "mp4", "mov", "webm": return "film"
        case "zip": return "doc.zipper"
        default: return "doc"
        }
    }

    private func open() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let data = try await source.data(path)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-files", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(MediaRefs.name(path))
            try data.write(to: url, options: .atomic)
            previewURL = url
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

/// The system share sheet: Quick Look preview, Save to Files, AirDrop, other apps.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

private struct ImageViewer: View {
    let image: UIImage
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var share = false

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView([.horizontal, .vertical], showsIndicators: false) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(width: geo.size.width * scale, height: geo.size.height * scale)
                }
                .gesture(MagnifyGesture().onChanged { scale = max(1, min(5, $0.magnification)) })
                .onTapGesture(count: 2) { withAnimation(.snappy) { scale = scale > 1 ? 1 : 2.5 } }
            }
            .background(Color.black)
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { share = true } label: { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Share")
                }
            }
            .sheet(isPresented: $share) { ShareSheet(items: [image]) }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Markdown artifacts

/// A markdown file the agent wrote or edited, under the tool steps: name, path, first lines, Open.
struct MarkdownArtifactCard: View {
    let artifact: MarkdownArtifact
    @Environment(\.mediaSource) private var source
    @State private var open = false

    var body: some View {
        Button { Haptics.tap(); open = true } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Image(systemName: "doc.richtext").font(.title3).foregroundStyle(Theme.textSecondary).frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(artifact.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                        Text((artifact.edited ? "Edited · " : "Markdown · ") + artifact.path)
                            .font(.caption).foregroundStyle(Theme.textTertiary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Text("Open")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Theme.surfaceRaised, in: Capsule())
                        .foregroundStyle(Theme.textPrimary)
                }
                if !artifact.preview.isEmpty {
                    Text(artifact.preview)
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Theme.codeBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.stroke))
        }
        .buttonStyle(.plain)
        .disabled(source == nil)
        .accessibilityLabel("Markdown file \(artifact.name). Open")
        .fullScreenCover(isPresented: $open) {
            if let source { MarkdownArtifactView(path: artifact.path, source: source) }
        }
    }
}

/// Full-screen preview of a markdown file on the machine, with an Edit mode that saves back.
/// Always reads the file fresh on open (the agent may have changed it since the tool call).
struct MarkdownArtifactView: View {
    let path: String
    let source: MediaSource
    @Environment(\.dismiss) private var dismiss
    @State private var original = ""
    @State private var draft = ""
    @State private var loaded = false
    @State private var loadError: String?
    @State private var truncated = false
    @State private var editing = false
    @State private var saving = false
    @State private var toast: String?
    @State private var toastIsError = false
    @State private var confirmDiscard = false
    @State private var confirmOverwrite = false

    private var dirty: Bool { loaded && draft != original }
    private var canEdit: Bool { loaded && !truncated }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
                .navigationTitle(MediaRefs.name(path))
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(dirty ? "Cancel" : "Done") { if dirty { confirmDiscard = true } else { dismiss() } }
                    }
                    ToolbarItem(placement: .principal) {
                        Picker("Mode", selection: $editing) {
                            Text("Preview").tag(false)
                            Text("Edit").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 170)
                        .disabled(!canEdit)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        if saving {
                            ProgressView()
                        } else {
                            Button("Save") { Task { await save(force: false) } }
                                .fontWeight(.semibold)
                                .disabled(!dirty)
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    if let toast {
                        Text(toast)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(toastIsError ? Theme.danger : Theme.textPrimary, in: Capsule())
                            .foregroundStyle(toastIsError ? Color.white : Theme.onPrimary)
                            .padding(.horizontal, 24).padding(.bottom, 24)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
        }
        .interactiveDismissDisabled(dirty)
        .task { await load() }
        .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .alert("The file changed on the machine", isPresented: $confirmOverwrite) {
            Button("Overwrite", role: .destructive) { Task { await save(force: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It was changed since you opened it (maybe by Hermes). Replace it with your version?")
        }
    }

    @ViewBuilder private var content: some View {
        if !loaded, let loadError {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(Theme.textSecondary)
                Text(loadError).font(.subheadline).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                pill("Try again", style: .secondary) { Task { await load() } }
            }
            .padding(32)
        } else if !loaded {
            ProgressView().tint(Theme.textSecondary)
        } else if editing {
            TextEditor(text: $draft)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(Theme.textPrimary)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 12)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(source.resolve(path))
                        .font(.caption.monospaced()).foregroundStyle(Theme.textTertiary)
                        .textSelection(.enabled)
                    if truncated {
                        Label("Only the first 512 KB is shown, so editing is off.", systemImage: "info.circle")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                    }
                    if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("This file is empty.").font(.subheadline).foregroundStyle(Theme.textTertiary)
                    } else {
                        MarkdownText(text: draft)
                    }
                }
                .padding(18)
                .frame(maxWidth: Theme.maxContentWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .refreshable { if !dirty { await load() } }
        }
    }

    private func load() async {
        do {
            let f = try await source.readText(path)
            guard !f.binary else { loadError = "This doesn't look like a text file."; return }
            let keepEdits = dirty
            original = f.text
            if !keepEdits { draft = f.text }
            truncated = f.truncated
            if truncated { editing = false }
            loaded = true
            loadError = nil
        } catch {
            if loaded { show(error.localizedDescription, isError: true) } else { loadError = error.localizedDescription }
        }
    }

    private func save(force: Bool) async {
        guard dirty, canEdit, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            if !force {
                // The server doesn't check for edits made meanwhile; the client does (re-read before save).
                let now = try await source.readText(path)
                if now.text != original { confirmOverwrite = true; return }
            }
            let text = draft
            try await source.writeText(path, text)
            original = text
            Haptics.success()
            show("Saved", isError: false)
        } catch {
            Haptics.warning()
            show(error.localizedDescription, isError: true)
        }
    }

    private func show(_ text: String, isError: Bool) {
        toastIsError = isError
        withAnimation(.snappy) { toast = text }
        Task {
            try? await Task.sleep(for: .seconds(isError ? 4 : 2))
            withAnimation(.snappy) { if toast == text { toast = nil } }
        }
    }
}
