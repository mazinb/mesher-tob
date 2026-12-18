import SwiftUI
import WebKit

// MARK: - Environment

private struct ArtifactBookKey: EnvironmentKey { static let defaultValue: ArtifactBook? = nil }
extension EnvironmentValues {
    /// The chat's artifact panel, when the screen has one (Bot Chat); cards select into it.
    var artifactBook: ArtifactBook? {
        get { self[ArtifactBookKey.self] }
        set { self[ArtifactBookKey.self] = newValue }
    }
}

extension ArtifactKind {
    var icon: String { self == .html ? "chevron.left.forwardslash.chevron.right" : "doc.richtext" }
    var label: String { self == .html ? "Interactive page" : "Markdown" }
}

// MARK: - Inline card

/// A file the agent wrote or edited, under the tool steps. Tapping selects it in the pinned panel;
/// where there's no panel (group chats) it opens full screen.
struct ArtifactCard: View {
    let ref: ArtifactRef
    @Environment(\.mediaSource) private var source
    @Environment(\.artifactBook) private var book
    @State private var standalone = false

    var body: some View {
        Button {
            Haptics.tap()
            let path = source?.resolve(ref.path) ?? ref.path
            if let book, book.artifacts.contains(where: { $0.path == path }) { book.select(path) } else { standalone = true }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Image(systemName: ref.kind.icon).font(.title3).foregroundStyle(Theme.textSecondary).frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ref.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                        Text((ref.edited ? "Edited · " : ref.kind.label + " · ") + ref.path)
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
                if !ref.preview.isEmpty {
                    Text(ref.preview)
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
        .accessibilityLabel("\(ref.kind.label) \(ref.name). Open")
        .fullScreenCover(isPresented: $standalone) {
            if let source { ArtifactStandaloneView(path: ref.path, source: source).inAppBrowser() }
        }
    }
}

// MARK: - Pinned panel

/// Above the chat: hidden with no artifacts, a one-line bar when collapsed, the live pane when expanded.
struct ArtifactPanel: View {
    let book: ArtifactBook
    let source: MediaSource?
    @State private var fullScreen = false

    var body: some View {
        if !book.isEmpty, let source, let art = book.selected {
            VStack(spacing: 0) {
                if book.expanded {
                    ArtifactPane(book: book, source: source, fullScreen: false,
                                 onFullScreen: { fullScreen = true },
                                 onClose: { withAnimation(.snappy) { book.setExpanded(false) } })
                        .containerRelativeFrame(.vertical) { h, _ in h * 0.42 }
                } else {
                    collapsedBar(art)
                }
                Rectangle().fill(Theme.stroke).frame(height: 1)
            }
            .background(Theme.surface)
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: art.path) { await pollPlan(source) }
            .fullScreenCover(isPresented: $fullScreen) {
                NavigationStack {
                    ArtifactPane(book: book, source: source, fullScreen: true, onFullScreen: nil,
                                 onClose: { fullScreen = false })
                }
                .inAppBrowser()
            }
        }
    }

    /// A selected plan file is re-read every few seconds while it's live (every 30 s otherwise), so the
    /// checklist, spinners and the collapsed summary follow Hermes's ticks without a pull to refresh.
    private func pollPlan(_ source: MediaSource) async {
        let account = source.machine.cacheID
        while !Task.isCancelled && account == source.machine.cacheID {
            guard let art = book.selected, art.kind == .markdown else { return }
            let plan = art.latestContent.flatMap(PlanParser.parse)
            if art.latestContent != nil && plan == nil { return }   // an ordinary markdown file
            try? await Task.sleep(for: .seconds(plan?.isLive == false ? 30 : 6))
            if Task.isCancelled { return }
            guard book.selected?.path == art.path, !book.isDirty(art.path), !book.editing.contains(art.path) else { continue }
            if source.machine.isConnected, account == source.machine.cacheID,
               let f = try? await source.readText(art.path), !f.binary, !Task.isCancelled,
               account == source.machine.cacheID, book.selected?.latestContent == art.latestContent {
                book.recordRead(art.path, text: f.text, truncated: f.truncated)
            }
        }
    }

    private func collapsedBar(_ art: Artifact) -> some View {
        Button { Haptics.tap(); withAnimation(.snappy) { book.setExpanded(true) } } label: {
            HStack(spacing: 10) {
                let plan = art.latestContent.flatMap(PlanParser.parse)
                Image(systemName: plan != nil ? "checklist" : art.kind.icon).font(.subheadline).foregroundStyle(Theme.textSecondary)
                Text(plan?.title ?? art.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                if let plan { PlanBarSummary(plan: plan) }
                if book.artifacts.count > 1 {
                    Text("· \(book.artifacts.count) files").font(.caption).foregroundStyle(Theme.textTertiary)
                }
                if book.unseen {
                    HStack(spacing: 4) {
                        Circle().fill(Theme.success).frame(width: 7, height: 7)
                        Text("Updated").font(.caption.weight(.medium)).foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Artifacts: \(art.name). Expand")
    }
}

/// A path a reply mentions (not a tool artifact): the same pane, full screen, on a one-file book.
struct ArtifactStandaloneView: View {
    let source: MediaSource
    @State private var book: ArtifactBook
    @Environment(\.dismiss) private var dismiss

    init(path: String, source: MediaSource) {
        self.source = source
        _book = State(initialValue: ArtifactBook(single: source.resolve(path)))
    }

    var body: some View {
        NavigationStack {
            ArtifactPane(book: book, source: source, fullScreen: true, onFullScreen: nil, onClose: { dismiss() })
        }
    }
}

// MARK: - Pane (panel body and full screen)

struct ArtifactPane: View {
    let book: ArtifactBook
    let source: MediaSource
    let fullScreen: Bool
    let onFullScreen: (() -> Void)?
    let onClose: () -> Void

    @State private var loading = false
    @State private var loadError: String?
    @State private var saving = false
    @State private var toast: String?
    @State private var toastIsError = false
    @State private var confirmDiscard = false
    @State private var discardThenClose = false
    @State private var confirmOverwrite = false
    @State private var planBusy = false

    private var art: Artifact? { book.selected }

    var body: some View {
        Group {
            if let art {
                let idx = index(art)
                let latest = idx == nil
                VStack(spacing: 0) {
                    if !fullScreen { header(art) }
                    if !(fullScreen && !book.isDirty(art.path)) { controls(art, idx: idx) }
                    Rectangle().fill(Theme.stroke).frame(height: 1)
                    content(art, idx: idx)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .task(id: latest ? art.path : "") { if latest { await load(art.path) } }
            } else {
                Color.clear
            }
        }
        .background(fullScreen ? Theme.background : Theme.surface)
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(toastIsError ? Theme.danger : Theme.textPrimary, in: Capsule())
                    .foregroundStyle(toastIsError ? Color.white : Theme.onPrimary)
                    .padding(.horizontal, 24).padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .modifier(FullScreenChrome(enabled: fullScreen, title: art?.name ?? "", artifacts: book.artifacts,
                                   dirty: art.map { book.isDirty($0.path) } ?? false,
                                   trailing: { versionTrailing(art) },
                                   onDone: {
                                       if book.isSingle, let a = art, book.isDirty(a.path) { discardThenClose = true; confirmDiscard = true }
                                       else { onClose() }
                                   },
                                   select: { book.select($0, expand: false) }))
        .interactiveDismissDisabled(fullScreen && book.isSingle && (art.map { book.isDirty($0.path) } ?? false))
        .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) {
                if let a = art { book.drafts[a.path] = nil; book.editing.remove(a.path) }
                if discardThenClose { onClose() }
                discardThenClose = false
            }
            Button("Keep editing", role: .cancel) { discardThenClose = false }
        }
        .alert("The file changed on the machine", isPresented: $confirmOverwrite) {
            Button("Overwrite", role: .destructive) { Task { await save(force: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It was changed since you started editing (maybe by Hermes). Replace it with your version?")
        }
    }

    /// Version being viewed; nil = the latest (live) one.
    private func index(_ art: Artifact) -> Int? {
        guard let i = book.viewing[art.path], i >= 0, i < art.versions.count - 1 else { return nil }
        return i
    }

    // Row 1 (panel only): switcher chips or the name, full screen, collapse.
    private func header(_ art: Artifact) -> some View {
        HStack(spacing: 8) {
            if book.artifacts.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(book.artifacts) { a in chip(a, selected: a.path == art.path) }
                    }
                    .padding(.horizontal, 12)
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: art.kind.icon).font(.subheadline).foregroundStyle(Theme.textSecondary)
                    Text(art.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                }
                .padding(.leading, 16)
                Spacer(minLength: 0)
            }
            if let onFullScreen {
                Button { Haptics.tap(); onFullScreen() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.subheadline.weight(.medium))
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Full screen")
            }
            Button { Haptics.tap(); onClose() } label: {
                Image(systemName: "chevron.up").font(.subheadline.weight(.semibold)).frame(width: 36, height: 36)
            }
            .padding(.trailing, 6)
            .accessibilityLabel("Collapse")
        }
        .foregroundStyle(Theme.textPrimary)
        .frame(height: 44)
    }

    private func chip(_ a: Artifact, selected: Bool) -> some View {
        Button { Haptics.tap(); withAnimation(.snappy) { book.select(a.path) } } label: {
            HStack(spacing: 5) {
                Image(systemName: a.kind.icon).font(.caption2)
                Text(a.name).font(.caption.weight(.semibold)).lineLimit(1)
                if book.dotted.contains(a.path) { Circle().fill(Theme.success).frame(width: 6, height: 6) }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(selected ? Theme.textPrimary : Theme.surfaceRaised, in: Capsule())
            .foregroundStyle(selected ? Theme.onPrimary : Theme.textPrimary)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func versionTrailing(_ art: Artifact?) -> some View {
        if let art, art.versions.count > 1 {
            let dirty = book.isDirty(art.path)
            let n = art.versions.count
            let idx = index(art)
            let shown = idx ?? max(n - 1, 0)
            HStack(spacing: 0) {
                Button { step(art, to: shown - 1) } label: { Image(systemName: "chevron.left").frame(width: 24, height: 28) }
                    .disabled(dirty || shown == 0)
                Text(idx == nil ? "v\(n)" : "v\(shown + 1)/\(n)")
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    .frame(minWidth: 30)
                Button { step(art, to: shown + 1) } label: { Image(systemName: "chevron.right").frame(width: 24, height: 28) }
                    .disabled(dirty || idx == nil)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 2)
            .background(Theme.surfaceRaised, in: Capsule())
        }
    }

    // Row 2: version stepper, Save / Discard.
    private func controls(_ art: Artifact, idx: Int?) -> some View {
        let dirty = book.isDirty(art.path)
        let n = art.versions.count
        let shown = idx ?? max(n - 1, 0)
        return HStack(spacing: 8) {
            if n > 1 {
                HStack(spacing: 2) {
                    Button { step(art, to: shown - 1) } label: { Image(systemName: "chevron.left").frame(width: 28, height: 28) }
                        .disabled(dirty || shown == 0)
                    Text(idx == nil ? "Latest · v\(n)" : "v\(shown + 1) of \(n)")
                        .font(.caption.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                        .frame(minWidth: 72)
                    Button { step(art, to: shown + 1) } label: { Image(systemName: "chevron.right").frame(width: 28, height: 28) }
                        .disabled(dirty || idx == nil)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            }
            Spacer(minLength: 4)

            if dirty {
                Button { confirmDiscard = true } label: { Image(systemName: "arrow.uturn.backward").frame(width: 28, height: 28) }
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityLabel("Discard changes")
                if saving {
                    ProgressView().controlSize(.small).frame(width: 44)
                } else {
                    Button("Save") { Task { await save(force: false) } }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
    }

    @ViewBuilder
    private func content(_ art: Artifact, idx: Int?) -> some View {
        let editing = book.editing.contains(art.path)
        let text: String? = idx.map { art.versions[$0].content } ?? (book.drafts[art.path]?.text ?? art.latestContent)
        VStack(spacing: 0) {
            if let note = note(art, idx: idx) {
                Text(note).font(.caption).foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 6)
            }
            if let text {
                if editing && idx == nil && !art.truncated {
                    TextEditor(text: Binding(get: { book.drafts[art.path]?.text ?? text },
                                             set: { book.drafts[art.path, default: ArtifactDraft(base: art.latestContent ?? "", text: "")].text = $0 }))
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(Theme.textPrimary)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 12)
                } else if editing {
                    ScrollView {
                        Text(text).font(.system(.footnote, design: .monospaced)).foregroundStyle(Theme.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                } else if art.kind == .html {
                    SandboxedHTMLView(html: text)
                } else if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("This file is empty.").font(.subheadline).foregroundStyle(Theme.textTertiary).padding(24)
                    Spacer()
                } else if let plan = PlanParser.parse(text) {
                    let enabled = idx == nil && !art.truncated && book.controlledPlans.contains(art.path)
                        && source.machine.isConnected && PlanParser.compatible(text, path: art.path)
                    ScrollView {
                        PlanChecklistView(
                            plan: plan,
                            onSetState: enabled ? { s in Task { await editPlan(art.path, expected: text, reason: "Set plan \(plan.slug) to \(s.rawValue)") { PlanParser.setState($0, to: s) } } } : nil,
                            onApprove: enabled && plan.state == .active ? { st in Task { await editPlan(art.path, expected: text, reason: "Approve \(plan.slug) step \(st.id): \(st.title.prefix(80))") { PlanParser.approve($0, step: st.id) } } } : nil,
                            busy: planBusy,
                            highlight: book.focusStep,
                            autoApprove: book.approveStep,
                            onAutoApproved: { book.approveStep = nil })
                    }
                    .refreshable { if idx == nil && !book.isDirty(art.path) { await load(art.path) } }
                } else {
                    ScrollView {
                        MarkdownText(text: text)
                            .padding(16)
                            .frame(maxWidth: Theme.maxContentWidth, alignment: .leading)
                            .frame(maxWidth: .infinity)
                    }
                    .refreshable { if idx == nil && !book.isDirty(art.path) { await load(art.path) } }
                }
            } else if idx != nil {
                Spacer()
                Text("This version wasn't kept on the phone.").font(.subheadline).foregroundStyle(Theme.textTertiary)
                Spacer()
            } else if let loadError {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(Theme.textSecondary)
                    Text(loadError).font(.subheadline).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                    pill("Try again", style: .secondary) { Task { await load(art.path) } }
                }
                .padding(24)
                Spacer()
            } else {
                Spacer()
                ProgressView().tint(Theme.textSecondary)
                Spacer()
            }
        }
    }

    private func note(_ art: Artifact, idx: Int?) -> String? {
        if let idx {
            let v = art.versions[idx]
            return (v.byPhone ? "Saved from the phone · " : "Written by the bot · ")
                + Date(timeIntervalSince1970: v.at).formatted(date: .abbreviated, time: .shortened)
        }
        if art.truncated { return "Only the first 512 KB is shown, so editing is off." }
        if book.offline.contains(art.path), art.latestContent != nil {
            let at = art.currentAt.map { " · " + Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .shortened) } ?? ""
            return "Offline copy" + at
        }
        return nil
    }

    private func step(_ art: Artifact, to i: Int) {
        Haptics.tap()
        let last = art.versions.count - 1
        book.viewing[art.path] = (i >= last) ? nil : max(i, 0)
    }

    private func setEditing(_ art: Artifact, _ on: Bool) {
        if on {
            book.editing.insert(art.path)
            if book.drafts[art.path] == nil, index(art) == nil, let c = art.latestContent {
                book.drafts[art.path] = ArtifactDraft(base: c, text: c)
            }
        } else {
            book.editing.remove(art.path)
            if !book.isDirty(art.path) { book.drafts[art.path] = nil }
        }
    }

    private func load(_ path: String) async {
        loading = true
        defer { loading = false }
        do {
            let f = try await source.readText(path)
            guard !f.binary else { loadError = "This doesn't look like a text file."; return }
            book.recordRead(path, text: f.text, truncated: f.truncated)
            loadError = nil
        } catch is CancellationError {
        } catch {
            if Task.isCancelled { return }
            book.offline.insert(path)
            if book.selected?.latestContent == nil { loadError = error.localizedDescription }
        }
    }

    /// Pause / resume / stop / approve on a plan: re-read the file, make the one line edit, write it back.
    private func editPlan(_ path: String, expected: String, reason: String, _ change: (String) -> String?) async {
        guard !planBusy else { return }
        planBusy = true
        defer { planBusy = false }
        do {
            let m = source.machine
            let epoch = m.planEpoch
            guard m.isConnected, book.controlledPlans.contains(path),
                  await DeviceAuth.authenticate(reason) else {
                show("Plan unchanged. Device authentication required.", isError: true)
                return
            }
            guard epoch == m.planEpoch, !Task.isCancelled else { return }
            let paths = try await m.pinnedPlans(profile: source.profile)
            guard epoch == m.planEpoch, paths.contains(path) else {
                book.controlledPlans.remove(path)
                show("The plan is no longer available for control.", isError: true)
                return
            }
            let f = try await source.readText(path)
            guard !Task.isCancelled, epoch == m.planEpoch, m.isConnected,
                  !f.binary, !f.truncated, f.path == path, f.text.utf8.elementsEqual(expected.utf8),
                  book.selected?.path == path, !book.isDirty(path),
                  PlanParser.compatible(f.text, path: path),
                  let next = change(f.text), next != f.text else {
                show("Plan changed or unavailable. Refresh and review it again.", isError: true)
                return
            }
            try await source.writeText(path, next)
            guard epoch == m.planEpoch else { return }
            book.recordRead(path, text: next, truncated: false)
            Haptics.success()
        } catch {
            Haptics.warning()
            show(error.localizedDescription, isError: true)
        }
    }

    private func save(force: Bool) async {
        guard let art, let draft = book.drafts[art.path], draft.dirty, !art.truncated, !saving else { return }
        guard !PlanParser.isPlan(draft.text), !PlanParser.isPlan(draft.base),
              !book.controlledPlans.contains(art.path) else { return }
        saving = true
        defer { saving = false }
        do {
            if !force {
                // The server doesn't check for edits made meanwhile; the client does (re-read before save).
                let now = try await source.readText(art.path)
                if now.text != draft.base { confirmOverwrite = true; return }
            }
            try await source.writeText(art.path, draft.text)
            book.recordSave(art.path, text: draft.text)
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

/// Full-screen navigation bar: Done, the name (a switcher menu when there are several), nothing else.
private struct FullScreenChrome<Trailing: View>: ViewModifier {
    let enabled: Bool
    let title: String
    let artifacts: [Artifact]
    let dirty: Bool
    @ViewBuilder var trailing: () -> Trailing
    let onDone: () -> Void
    let select: (String) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .navigationBarTitleDisplayMode(.inline)
                .workspaceBar()
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("Done", action: onDone) }
                    ToolbarItem(placement: .principal) {
                        if artifacts.count > 1 {
                            Menu {
                                ForEach(artifacts) { a in Button(a.name) { select(a.path) } }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(title).font(.headline).lineLimit(1)
                                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(Theme.textPrimary)
                            }
                            .disabled(dirty)
                        } else {
                            Text(title).font(.headline).lineLimit(1)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) { trailing() }
                }
        } else {
            content
        }
    }
}

// MARK: - Sandboxed HTML

/// Renders an HTML artifact with inline JS and no network: opaque `about:blank` origin, injected CSP,
/// content rules blocking remote / file loads, navigation locked to `about:`, no bridge, non-persistent storage.
/// Web links the user taps are handed to `openURL` (the in-app browser), never loaded in the sandbox.
struct SandboxedHTMLView: UIViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        cfg.dataDetectorTypes = []
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.allowsLinkPreview = false
        wv.allowsBackForwardNavigationGestures = false
        context.coordinator.webView = wv
        context.coordinator.load(html)
        return wv
    }

    func updateUIView(_ wv: WKWebView, context: Context) {
        context.coordinator.openURL = context.environment.openURL
        context.coordinator.load(html)
    }

    static func dismantleUIView(_ wv: WKWebView, coordinator: Coordinator) {
        wv.stopLoading()
        wv.navigationDelegate = nil
        wv.uiDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        weak var webView: WKWebView?
        var openURL: OpenURLAction?
        private var loaded: String?
        private var rulesAdded = false

        func load(_ html: String) {
            guard html != loaded, let wv = webView else { return }
            loaded = html
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.rulesAdded, let rules = await SandboxRules.list() {
                    wv.configuration.userContentController.add(rules)
                    self.rulesAdded = true
                }
                guard self.loaded == html else { return }
                wv.loadHTMLString(ArtifactLogic.sandboxed(html), baseURL: nil)
            }
        }

        /// Only the page itself (`about:blank`, anchors, srcdoc) and data/blob subframes; links, redirects,
        /// meta refresh and form posts are cancelled. A tapped web link opens in the in-app browser instead.
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            let scheme = navigationAction.request.url?.scheme?.lowercased() ?? "about"
            let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            if scheme == "about" { return .allow }
            if mainFrame { openTappedLink(navigationAction) }
            if !mainFrame && (scheme == "data" || scheme == "blob") { return .allow }
            return .cancel
        }

        /// No new windows (`window.open`, target=_blank); a tapped target=_blank link opens in the in-app browser.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            openTappedLink(navigationAction)
            return nil
        }

        /// Only user taps on http(s) links; script-driven navigation stays blocked.
        private func openTappedLink(_ navigationAction: WKNavigationAction) {
            guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url,
                  BrowserLogic.isWeb(url), let openURL else { return }
            Task { @MainActor in openURL(url) }
        }
    }
}

/// Content rules that block every remote and file load (defense in depth under the CSP).
@MainActor
enum SandboxRules {
    private static var cached: WKContentRuleList?
    private static var tried = false

    static func list() async -> WKContentRuleList? {
        if tried { return cached }
        let filters = ["^https?:", "^wss?:", "^ftp:", "^file:"]
        let json = "[" + filters.map { "{\"trigger\":{\"url-filter\":\"\($0)\"},\"action\":{\"type\":\"block\"}}" }.joined(separator: ",") + "]"
        cached = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "hermes-artifact-sandbox", encodedContentRuleList: json)
        tried = true
        return cached
    }
}
