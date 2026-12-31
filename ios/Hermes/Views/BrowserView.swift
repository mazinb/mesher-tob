import SwiftUI
import UIKit
import WebKit

// MARK: - Entry points

/// Opens the in-app browser (a blank one with nil). Set by `.inAppBrowser()`.
private struct OpenBrowserKey: EnvironmentKey { static let defaultValue: (URL?) -> Void = { _ in } }
extension EnvironmentValues {
    var openBrowser: (URL?) -> Void {
        get { self[OpenBrowserKey.self] }
        set { self[OpenBrowserKey.self] = newValue }
    }
}

private struct BrowserRequest: Identifiable {
    let id = UUID()
    let url: URL?
}

/// Web links tapped under this view (chat text, markdown, artifact pages) open in the in-app browser
/// instead of Safari; other schemes (mailto:, tel:) still go to the system.
private struct InAppBrowser: ViewModifier {
    @State private var request: BrowserRequest?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard BrowserLogic.isWeb(url) else { return .systemAction }
                request = BrowserRequest(url: url)
                return .handled
            })
            .environment(\.openBrowser, { url in request = BrowserRequest(url: url) })
            .fullScreenCover(item: $request) { req in BrowserView(initialURL: req.url) }
    }
}

extension View {
    func inAppBrowser() -> some View { modifier(InAppBrowser()) }
}

// MARK: - Storage

/// One persistent website data store for the in-app browser, kept apart from the app's other web views,
/// so cookies and logins survive restarts and can be cleared from Settings.
@MainActor
enum BrowserStore {
    private static let identifier = UUID(uuidString: "6F1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!
    static let shared = WKWebsiteDataStore(forIdentifier: identifier)

    static func clear() async {
        await shared.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
}

enum BrowserLogic {
    static func isWeb(_ url: URL) -> Bool {
        let s = url.scheme?.lowercased()
        return s == "http" || s == "https"
    }

    /// A typed address or a search: "example.com" → https://example.com, anything else → a web search.
    static func url(for input: String) -> URL? {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let u = URL(string: t), u.scheme != nil, u.host() != nil { return u }
        if !t.contains(" "), t.contains("."), let u = URL(string: "https://" + t), u.host() != nil { return u }
        var c = URLComponents(string: "https://www.google.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: t)]
        return c.url
    }
}

// MARK: - Browser

@MainActor @Observable
final class BrowserModel {
    let webView: WKWebView
    var url: URL?
    var title = ""
    var progress = 0.0
    var isLoading = false
    var canGoBack = false
    var canGoForward = false
    @ObservationIgnored private var observers: [NSKeyValueObservation] = []
    @ObservationIgnored private let navigator = BrowserNavigator()
    var pageRevision: Int { navigator.pageRevision }
    func onPageChange(_ callback: @escaping @MainActor () -> Void) { navigator.changed = callback }

    init() {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = BrowserStore.shared
        cfg.allowsInlineMediaPlayback = true
        // Lock the layout scale so taps never turn into double-tap / pinch zoom.
        let viewportScript = WKUserScript(source: """
            var meta = document.querySelector('meta[name=viewport]');
            if (!meta) { meta = document.createElement('meta'); meta.name = 'viewport'; document.head.appendChild(meta); }
            meta.content = 'width=device-width, initial-scale=1.0, maximum-scale=1.0, minimum-scale=1.0, user-scalable=no, viewport-fit=cover';
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(viewportScript)
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.scrollView.minimumZoomScale = 1.0
        webView.scrollView.maximumZoomScale = 1.0
        webView.scrollView.bouncesZoom = false
        webView.scrollView.delaysContentTouches = false
        webView.isUserInteractionEnabled = true
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = navigator
        webView.uiDelegate = navigator
        observers = [
            webView.observe(\.url) { [weak self] wv, _ in Task { @MainActor in self?.url = wv.url } },
            webView.observe(\.title) { [weak self] wv, _ in Task { @MainActor in self?.title = wv.title ?? "" } },
            webView.observe(\.estimatedProgress) { [weak self] wv, _ in
                Task { @MainActor in
                    // estimatedProgress fires constantly during a load; only republish
                    // real steps so the SwiftUI view doesn't re-render on every tick.
                    let p = wv.estimatedProgress
                    guard self == nil || abs(p - (self?.progress ?? 0)) >= 0.02 || p >= 1.0 else { return }
                    self?.progress = p
                }
            },
            webView.observe(\.isLoading) { [weak self] wv, _ in Task { @MainActor in self?.isLoading = wv.isLoading } },
            webView.observe(\.canGoBack) { [weak self] wv, _ in Task { @MainActor in self?.canGoBack = wv.canGoBack } },
            webView.observe(\.canGoForward) { [weak self] wv, _ in Task { @MainActor in self?.canGoForward = wv.canGoForward } },
        ]
    }

    func load(_ url: URL) { webView.load(URLRequest(url: url)) }
}

/// Full-screen browser: address / search bar, back, forward, reload, share, open in Safari, close.
/// Given a chat's agent, it shows that chat's page, the "Let Hermes control" switch and the action strip.
struct BrowserView: View {
    let initialURL: URL?
    var agent: BrowserAgent?
    @Environment(\.dismiss) private var dismiss
    @State private var model: BrowserModel
    @State private var address = ""
    @FocusState private var addressFocused: Bool

    init(initialURL: URL?, agent: BrowserAgent? = nil) {
        self.initialURL = initialURL
        self.agent = agent
        _model = State(initialValue: agent?.model ?? BrowserModel())
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ZStack(alignment: .top) {
                BrowserWebView(model: model)
                if model.isLoading {
                    ProgressView(value: model.progress).tint(Theme.textPrimary).frame(height: 2)
                }
            }
            .overlay(alignment: .bottom) { actionStrip }
            if let agent {
                if let results = agent.pendingResults {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Review data before sharing").font(.headline)
                        ScrollView { Text(results).font(.caption.monospaced()) }.frame(maxHeight: 150)
                        HStack {
                            Button("Discard", role: .cancel) { agent.userTookOver() }
                            Spacer()
                            Button("Send to Hermes") { agent.sendReviewedResults() }.buttonStyle(.borderedProminent)
                        }
                    }.padding()
                } else if let step = agent.pendingApproval {
                    VStack(alignment: .leading, spacing: 6) {
                        ScrollView { Text(step).font(.caption.monospaced()) }.frame(maxHeight: 110)
                        Text("This step may change the site. Review the results before sending.").font(.caption)
                        HStack {
                            Button("Stop", role: .cancel) { agent.decide(false) }
                            Spacer()
                            Button("Allow once") { agent.decide(true) }.buttonStyle(.borderedProminent)
                        }
                    }.padding()
                }
                controlRow(agent)
            }
            bottomBar
        }
        .background(Theme.background.ignoresSafeArea())
        .onAppear {
            address = model.url?.absoluteString ?? ""
            if let initialURL { model.load(initialURL) } else if model.url == nil && agent?.running != true { addressFocused = true }
        }
        .onDisappear { agent?.enabled = false }
        .onChange(of: model.url) { _, u in if !addressFocused { address = u?.absoluteString ?? "" } }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: { Image(systemName: "xmark").font(.body.weight(.semibold)) }
                .accessibilityLabel("Close browser")
            HStack(spacing: 6) {
                Image(systemName: model.url?.scheme == "https" ? "lock.fill" : "magnifyingglass")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
                TextField("Search or enter address", text: $address)
                    .focused($addressFocused)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { go() }
                    .font(.subheadline)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Button { if model.isLoading { model.webView.stopLoading() } else { model.webView.reload() } } label: {
                Image(systemName: model.isLoading ? "xmark.circle" : "arrow.clockwise")
            }
            .disabled(model.url == nil)
            .accessibilityLabel(model.isLoading ? "Stop" : "Reload")
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Theme.background)
    }

    private var bottomBar: some View {
        HStack {
            Button { model.webView.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!model.canGoBack).accessibilityLabel("Back")
            Spacer()
            Button { model.webView.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!model.canGoForward).accessibilityLabel("Forward")
            Spacer()
            if let url = model.url {
                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
            } else {
                Image(systemName: "square.and.arrow.up").foregroundStyle(Theme.textTertiary)
            }
            Spacer()
            Button { if let url = model.url { UIApplication.shared.open(url) } } label: { Image(systemName: "safari") }
                .disabled(model.url == nil).accessibilityLabel("Open in Safari")
        }
        .font(.system(size: 19, weight: .medium))
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 28).padding(.vertical, 10)
        .background(Theme.background)
        .overlay(alignment: .top) { Rectangle().fill(Theme.stroke).frame(height: 1) }
    }

    @ViewBuilder
    private var actionStrip: some View {
        if let step = agent?.strip {
            Label(step, systemImage: "sparkles")
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(Theme.onPrimary)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Theme.textPrimary.opacity(0.85), in: Capsule())
                .padding(.bottom, 10)
                .transition(.opacity)
                .animation(.snappy, value: step)
        }
    }

    private func controlRow(_ agent: BrowserAgent) -> some View {
        Toggle(isOn: Binding(get: { agent.enabled }, set: { agent.enabled = $0 })) {
            Label("Let Hermes control", systemImage: "sparkles").font(.footnote.weight(.medium))
        }
        .tint(Theme.success)
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(Theme.surface)
    }

    private func go() {
        guard let url = BrowserLogic.url(for: address) else { return }
        addressFocused = false
        model.load(url)
    }
}

private struct BrowserWebView: UIViewRepresentable {
    let model: BrowserModel

    func makeUIView(context: Context) -> WKWebView { model.webView }

    func updateUIView(_ wv: WKWebView, context: Context) {
        // Re-assert: navigation can reset zoom bounds on some pages.
        wv.scrollView.minimumZoomScale = 1.0
        wv.scrollView.maximumZoomScale = 1.0
        wv.scrollView.bouncesZoom = false
    }
}

/// Web pages load in the browser; mailto:, tel:, App Store and other app links go to the system.
@MainActor
final class BrowserNavigator: NSObject, WKNavigationDelegate, WKUIDelegate {
    var pageRevision = 0
    var changed: (@MainActor () -> Void)?
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        pageRevision += 1
        changed?()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else { return .allow }
        if ["http", "https", "about", "data", "blob"].contains(scheme) { return .allow }
        await UIApplication.shared.open(url)
        return .cancel
    }

    /// target=_blank and window.open load in the same view (single tab).
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }
}
