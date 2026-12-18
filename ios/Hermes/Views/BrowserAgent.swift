import Foundation
import SwiftUI
import WebKit

// MARK: - Protocol

/// One step Hermes asks the in-app browser to take, from a ```phone-browser block at the end of its reply.
struct BrowserAction {
    let name: String
    let args: [String: Any]

    func string(_ key: String) -> String? { args[key] as? String }
    func int(_ key: String) -> Int? {
        if let n = args[key] as? NSNumber { return n.intValue }
        return (args[key] as? String).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "# "))) }
    }
}

/// The chat-level browser protocol. Hermes learns it from a note the app adds to the first message it sends
/// in a chat (hidden from the transcript here); the app runs the block's actions and posts the results back
/// as a hidden message, which starts Hermes's next step. No gateway change.
enum BrowserProtocol {
    static let fence = "phone-browser"
    static let resultPrefix = "[phone-browser result]"
    static let maxActionsPerLoop = 25
    static let maxActionsPerBlock = 12
    private static let open = "<phone-browser-protocol>"
    private static let close = "</phone-browser-protocol>"

    static let preamble = """


    \(open)
    (Added by the Hermes iOS app, not typed by the user.) This app has an in-app browser on the user's iPhone that you can drive. When the user asks you to open, read, browse, fill in or use a website, use it instead of your own browser or web tools: write one short sentence saying what you'll do, then end your reply with one block:
    ```phone-browser
    {"actions":[{"action":"open_url","url":"https://example.com"},{"action":"get_page"}]}
    ```
    Actions: open_url {url} · get_page {start?} (fields grouped by section with [id], kind, label, value, required, disabled, options; page text; errors; captcha) · click {id} · type {id, text} · select_option {id, value} (native or custom dropdowns) · set_date {id, date: "YYYY-MM-DD"} · check / uncheck {id} · press_key {key, id?} · scroll {id? or dy or to: "top"/"bottom"} · wait_for {text or selector, timeout_ms?, gone?} · submit {id?} · back · forward · wait {ms}. Targets: id from the latest get_page (or label / selector).
    To fill a form: get_page, then fill every field you know in one block (up to \(maxActionsPerBlock) actions), then get_page again. Each result lists "changes" (new or removed fields, errors, URL); fix errors and fill fields that appeared. If a field is disabled, fill what it depends on first. If a captcha shows, ask the user to solve it, then wait_for. Ask the user for anything you don't know; never type passwords (the user types them). Never press the final submit / pay / confirm button without the user's go-ahead in chat. The app replies with a message starting "\(resultPrefix)" holding JSON results; send another block, or answer normally when done. The user sees every action and can stop you.
    \(close)
    """

    /// The text with the app's protocol note removed (for showing a sent message).
    static func strip(_ text: String) -> String {
        var t = text
        for (o, c) in [(open, close), (CarProtocol.open, CarProtocol.close)] {
            guard let a = t.range(of: o) else { continue }
            let end = t.range(of: c, range: a.upperBound..<t.endIndex)?.upperBound ?? t.endIndex
            t.removeSubrange(a.lowerBound..<end)
        }
        return t == text ? text : t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The actions in the last browser block of a reply, if any.
    static func actions(in reply: String) -> [BrowserAction]? {
        guard let re = try? NSRegularExpression(pattern: "```" + fence + "[ \\t]*\\n([\\s\\S]*?)```"),
              let m = re.matches(in: reply, range: NSRange(reply.startIndex..., in: reply)).last,
              let r = Range(m.range(at: 1), in: reply) else { return nil }
        guard NSMaxRange(m.range) <= reply.utf16.count,
              let whole = Range(m.range, in: reply),
              reply[whole.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              reply[r].utf8.count <= 32768 else { return nil }
        let list = parse(String(reply[r]))
        return list.isEmpty || list.count > maxActionsPerBlock ? nil : list
    }

    static func parse(_ json: String) -> [BrowserAction] {
        guard let data = json.data(using: .utf8), let any = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let raw: [Any]
        if let d = any as? [String: Any] { raw = (d["actions"] as? [Any]) ?? [d] } else { raw = (any as? [Any]) ?? [] }
        let supported: Set<String> = ["open_url", "get_page", "click", "type", "select_option",
            "set_date", "check", "uncheck", "press_key", "scroll", "wait_for", "submit", "back", "forward", "wait"]
        let actions: [BrowserAction] = raw.compactMap { item in
            guard let d = item as? [String: Any], let name = (d["action"] as? String)?.lowercased() else { return nil }
            guard supported.contains(name) else { return nil }
            return BrowserAction(name: name, args: d)
        }
        return actions.count == raw.count ? actions : []
    }

    /// One line for the chat log and the action strip.
    static func describe(_ a: BrowserAction) -> String {
        let target = a.int("id").map { "#\($0)" } ?? a.string("label").map { "“\($0)”" } ?? a.string("selector") ?? ""
        let short = { (t: String) in t.count > 30 ? String(t.prefix(30)) + "…" : t }
        switch a.name {
        case "open_url", "open":
            let raw = a.string("url") ?? ""
            return "Open " + (BrowserLogic.url(for: raw)?.host() ?? raw)
        case "get_page", "read": return "Read the page"
        case "click": return "Click \(target.isEmpty ? "“" + short(a.string("text") ?? "") + "”" : target)"
        case "type": return "Enter text in \(target)"
        case "select_option", "select": return "Choose “\(short(a.string("value") ?? a.string("option") ?? ""))” \(target.isEmpty ? "" : "in \(target)")"
        case "set_date": return "Set \(target.isEmpty ? "date" : target) to \(a.string("date") ?? "")"
        case "check": return "Check \(target)"
        case "uncheck": return "Uncheck \(target)"
        case "press_key": return "Press \(a.string("key") ?? "key")"
        case "wait_for": return "Wait for “\(short(a.string("text") ?? a.string("selector") ?? ""))”"
        case "submit": return "Submit"
        case "scroll": return a.string("to").map { "Scroll to \($0)" } ?? (target.isEmpty ? ((a.int("dy") ?? 1) < 0 ? "Scroll up" : "Scroll down") : "Scroll to \(target)")
        case "back": return "Back"
        case "forward": return "Forward"
        case "wait": return "Wait"
        default: return a.name
        }
    }

    static func pageAddress(_ url: URL?) -> String {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.string ?? ""
    }

    static func resultText(_ results: [[String: Any]], url: URL?, title: String) -> String {
        let payload: [String: Any] = ["results": results, "page": ["url": pageAddress(url), "title": title]]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])) ?? Data()
        let json = String(decoding: data, as: UTF8.self)
        if json.count > 16_000 { return resultPrefix + "\n" + #"{"error":"Result too large. Request fewer elements."}"# }
        return resultPrefix + "\n" + json
    }
}

// MARK: - Agent

/// A chat's browser and Hermes's control of it: the switch (per chat, off by default), the ask cards,
/// the action strip, and the step budget for one run of browser turns.
@MainActor @Observable
final class BrowserAgent {
    enum Ask: Equatable { case permission, limit }

    let model = BrowserModel()
    // Control is scoped to this browser session. Each action needs its own approval.
    var enabled = false {
        didSet { if !enabled { userTookOver() } }
    }
    private(set) var pendingResults: String?
    func sendReviewedResults() {
        guard enabled, showing, let results = pendingResults else { return }
        pendingResults = nil
        running = false
        strip = nil
        onResult?(results)
    }

    private(set) var pendingApproval: String?
    @ObservationIgnored private var decision: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var approvedPage: URL?

    func decide(_ allow: Bool) {
        let reply = decision
        decision = nil
        pendingApproval = nil
        let valid = allow && enabled && showing && approvedRevision == model.pageRevision && approvedPage == model.webView.url
        reply?.resume(returning: valid)
        if !valid { stopRun() }
    }

    private func confirm(_ action: BrowserAction) async -> Bool {
        guard enabled, showing, !Task.isCancelled else { return false }
        approvedPage = model.webView.url
        approvedRevision = model.pageRevision
        let host = approvedPage?.host() ?? "New tab"
        return await withCheckedContinuation { reply in
            decision = reply
            let details = (try? JSONSerialization.data(withJSONObject: action.args, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? action.name
            pendingApproval = host + " • " + details
        }
    }

    var showing = false
    var detent: PresentationDetent = .large
    var ask: Ask?
    var strip: String?
    private(set) var running = false
    /// Posts the results as a hidden message (Hermes's next step).
    @ObservationIgnored var onResult: ((String) -> Void)?
    @ObservationIgnored private var waiting: [BrowserAction] = []
    @ObservationIgnored private var used = 0
    @ObservationIgnored private var run: Task<Void, Never>?

    @ObservationIgnored private var approvedRevision = 0
    init(chatID _: String) {
        model.onPageChange { [weak self] in
            guard let self, self.decision != nil || self.pendingResults != nil else { return }
            self.stopRun()
        }
    }

    /// You opened a link or a blank browser in this chat.
    func open(_ url: URL?) {
        if let url { model.load(url) }
        detent = .large
        showing = true
    }

    /// A finished reply asked for browser actions.
    func handle(_ actions: [BrowserAction]) {
        guard !running, !actions.isEmpty else { return }
        waiting = actions
        if !enabled { ask = .permission; Haptics.warning(); return }
        if used + min(actions.count, BrowserProtocol.maxActionsPerBlock) > BrowserProtocol.maxActionsPerLoop {
            ask = .limit; Haptics.warning(); return
        }
        start()
    }

    func allow() {
        if ask == .permission { enabled = true } else { used = 0 }
        ask = nil
        handle(waiting)
    }

    func dismissAsk() {
        ask = nil
        waiting = []
    }

    /// You sent a message or pressed Stop: drop whatever Hermes was doing in the browser.
    func userTookOver() {
        used = 0
        dismissAsk()
        stopRun()
    }

    private func stopRun() {
        pendingResults = nil
        let pending = decision
        decision = nil
        pendingApproval = nil
        pending?.resume(returning: false)
        run?.cancel()
        run = nil
        running = false
        strip = nil
    }

    private func start() {
        let actions = Array(waiting.prefix(BrowserProtocol.maxActionsPerBlock))
        waiting = []
        running = true
        if !showing { detent = .medium; showing = true }
        run = Task { [weak self] in
            guard let self else { return }
            var results: [[String: Any]] = []
            for a in actions {
                if Task.isCancelled { return }
                guard await self.confirm(a), !Task.isCancelled, self.enabled,
                      self.approvedRevision == self.model.pageRevision, self.approvedPage == self.model.webView.url else {
                    if !Task.isCancelled { self.stopRun() }
                    return
                }
                self.strip = BrowserProtocol.describe(a)
                var r = await self.model.perform(a)
                guard !Task.isCancelled, self.enabled else { return }
                r["action"] = a.name
                results.append(r)
                self.used += 1
            }
            if Task.isCancelled { return }
            self.run = nil
            self.strip = nil
            self.pendingResults = BrowserProtocol.resultText(results, url: self.model.webView.url, title: self.model.webView.title ?? "")
        }
    }
}

// MARK: - Actions

extension BrowserModel {
    /// Runs one action in the page. The page runtime (BrowserScripts.core) runs in the app's own content world
    /// (the page can't see or tamper with it); it never reads cookies, storage or password / card / one-time-code values.
    func perform(_ a: BrowserAction) async -> [String: Any] {
        if !["open_url", "open", "back", "forward", "wait"].contains(a.name),
           webView.url?.scheme?.lowercased() != "https" {
            return ["ok": false, "error": "Open an HTTPS page first."]
        }
        switch a.name {
        case "open_url", "open":
            guard let raw = a.string("url"), let url = BrowserLogic.url(for: raw), url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else {
                return ["ok": false, "error": "Open an HTTPS address without embedded credentials."]
            }
            load(url)
            await settle()
            return page()
        case "back", "forward":
            let back = a.name == "back"
            guard back ? webView.canGoBack : webView.canGoForward else { return ["ok": false, "error": "Nothing to go \(a.name) to."] }
            if back { webView.goBack() } else { webView.goForward() }
            await settle()
            return page()
        case "wait":
            try? await Task.sleep(for: .milliseconds(min(max(a.int("ms") ?? 1000, 0), 10_000)))
            await settle()
            return await core("changes", [:]).merging(page()) { old, _ in old }
        default:
            // get_page, click, type, select_option, set_date, check, uncheck, press_key, submit, scroll, wait_for
            let r = await core(a.name, a.args)
            if r["navigated"] as? Bool == true || webView.isLoading {
                await settle()
                return r.merging(page()) { old, _ in old }
            }
            return r
        }
    }

    private func page() -> [String: Any] {
        ["ok": true, "url": BrowserProtocol.pageAddress(webView.url), "title": webView.title ?? ""]
    }

    /// Lets a navigation start, then waits (up to 20 s) for it to finish.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(400))
        let start = Date()
        while webView.isLoading, Date().timeIntervalSince(start) < 20 {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Runs an action in the page runtime. A navigation mid-action tears down the script; then wait for the
    /// new page and report what it shows.
    private func core(_ name: String, _ args: [String: Any]) async -> [String: Any] {
        do {
            let value = try await webView.callAsyncJavaScript(BrowserScripts.core, arguments: ["name": name, "args": args], in: nil, contentWorld: .defaultClient)
            if let s = value as? String, let d = s.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { return obj }
            return ["ok": true]
        } catch {
            guard name != "changes" else { return ["ok": false, "error": error.localizedDescription] }
            await settle()
            var r = await core("changes", [:])
            r["ok"] = true
            r["navigated"] = true
            r["note"] = "The page navigated during the action."
            return r
        }
    }
}

/// The page runtime, a function body for callAsyncJavaScript (name and args arrive as locals). Discovers fields
/// across shadow roots and same-origin frames, and drives framework widgets (Angular Material, React, etc.)
/// with real event sequences. Source of truth for tests: run it in Playwright WebKit against the target site.
private enum BrowserScripts {
    static let core = #"""
// Hermes in-app browser agent. Function body: called with name (action) and args (object); returns a JSON string.
// Shared DOM actions. Never access cookies or storage. Omit recognized sensitive input values.
const S = window.__hbState || (window.__hbState = { ids: new WeakMap(), els: new Map(), next: 1, last: null });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const norm = (s) => String(s || '').replace(/\s+/g, ' ').trim();
const clip = (s, n) => { s = norm(s); return s.length > n ? s.slice(0, n - 1) + '…' : s; };
const lower = (s) => norm(s).toLowerCase();

// ---- roots: document, open shadow roots, same-origin iframes
const roots = () => {
  const out = [];
  const visit = (root, depth) => {
    if (!root || depth > 6) return;
    out.push(root);
    const walker = (root.ownerDocument || root).createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
    for (let n = walker.nextNode(), i = 0; n && i < 20000; n = walker.nextNode(), i++) {
      if (n.shadowRoot) visit(n.shadowRoot, depth + 1);
      if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') {
        // skip ad frames; same-origin app frames are walked
        if (/(^|[^a-z])(ad|ads|google_ads|aswift|doubleclick|adsbygoogle)([^a-z]|$)/i.test((n.id || '') + ' ' + (n.name || '') + ' ' + (n.getAttribute('src') || ''))) continue;
        try { if (n.contentDocument && n.contentDocument.body) visit(n.contentDocument, depth + 1); } catch (e) {}
      }
    }
  };
  visit(document, 0);
  return out;
};
const qsa = (sel) => { const r = []; for (const root of roots()) { try { r.push(...root.querySelectorAll(sel)); } catch (e) {} } return r; };
const winOf = (el) => (el.ownerDocument && el.ownerDocument.defaultView) || window;
const styleOf = (el) => winOf(el).getComputedStyle(el);
const isVisible = (el) => {
  if (!el || !el.isConnected) return false;
  const r = el.getBoundingClientRect();
  if (r.width < 1 || r.height < 1) return false;
  const cs = styleOf(el);
  return cs.visibility !== 'hidden' && cs.display !== 'none';
};

// ---- element identity (stable ids per page)
const idOf = (el) => { let id = S.ids.get(el); if (!id) { id = S.next++; S.ids.set(el, id); S.els.set(id, new WeakRef(el)); } return id; };
const byId = (id) => { const ref = S.els.get(Number(id)); const el = ref && ref.deref(); return el && el.isConnected ? el : null; };

const CUSTOM_SELECT = 'mat-select,ng-select,[role="combobox"],[aria-haspopup="listbox"],.select2-selection,.choices,.v-select,.react-select__control,[class*="select__control"]';
const TOGGLE = 'mat-checkbox,mat-radio-button,mat-slide-toggle,[role="checkbox"],[role="radio"],[role="switch"]';
const NATIVE = 'a[href],button,input,select,textarea,summary,[contenteditable="true"],[contenteditable=""]';
const ROLES = '[role="button"],[role="link"],[role="option"],[role="tab"],[role="menuitem"],[role="menuitemradio"],[role="textbox"],[role="searchbox"],[role="spinbutton"],[role="treeitem"]';
const ALL = [NATIVE, ROLES, CUSTOM_SELECT, TOGGLE, '[onclick]', '[tabindex]:not([tabindex="-1"])'].join(',');
const CONTAINERS = 'mat-select,ng-select,mat-checkbox,mat-radio-button,mat-slide-toggle,button,a[href],[role="button"],[role="option"],[role="checkbox"],[role="radio"],[role="switch"],[role="tab"],[role="menuitem"],[role="combobox"],label,mat-chip,mat-option';

const typeOf = (el) => (el.getAttribute('type') || '').toLowerCase();
const isSecret = (el) => {
  const t = typeOf(el), ac = lower(el.getAttribute('autocomplete')), nm = lower(el.getAttribute('name') + ' ' + el.id);
  return t === 'password' || ac.includes('password') || ac.startsWith('cc-') || ac === 'one-time-code' || /\b(cvv|cvc|otp|card.?number)\b/.test(nm);
};
const kindOf = (el) => {
  const tag = el.tagName.toLowerCase(), t = typeOf(el), role = el.getAttribute('role');
  if (el.matches('mat-select,ng-select,.select2-selection,.choices,.v-select,.react-select__control,[class*="select__control"]')) return 'select*';
  if (tag === 'select') return 'select';
  if (tag === 'textarea') return 'textarea';
  if (tag === 'input') {
    if (t === 'checkbox' || t === 'radio') return t;
    if (['submit', 'button', 'reset', 'image'].includes(t)) return 'button';
    if (t === 'file') return 'file';
    if (role === 'combobox' || el.getAttribute('aria-autocomplete') || el.getAttribute('aria-haspopup') === 'listbox') return 'combobox';
    if (t === 'date' || t === 'datetime-local' || t === 'month' || el.matches('[matDatepicker],[ng-reflect-mat-datepicker],.mat-datepicker-input,[class*="datepicker"]')) return 'date';
    return t || 'text';
  }
  if (el.matches('mat-checkbox,[role="checkbox"]')) return 'checkbox';
  if (el.matches('mat-radio-button,[role="radio"]')) return 'radio';
  if (el.matches('mat-slide-toggle,[role="switch"]')) return 'switch';
  if (role === 'combobox' || el.getAttribute('aria-haspopup') === 'listbox') return 'select*';
  if (el.isContentEditable || role === 'textbox' || role === 'searchbox') return 'textbox';
  if (tag === 'a' || role === 'link') return 'link';
  if (role === 'option') return 'option';
  if (role === 'tab') return 'tab';
  if (role === 'menuitem' || role === 'menuitemradio') return 'menuitem';
  if (tag === 'button' || role === 'button' || tag === 'summary') return 'button';
  return 'clickable';
};
const isField = (k) => !['button', 'link', 'clickable', 'option', 'tab', 'menuitem'].includes(k);

const textById = (el, ids) => ids.split(/\s+/).map((i) => { const root = el.getRootNode(); const t = (root.getElementById ? root.getElementById(i) : null) || el.ownerDocument.getElementById(i); return t ? t.innerText || t.textContent : ''; }).join(' ');
const ownText = (el) => clip(el.innerText || el.textContent || '', 80);
const nearbyText = (el) => {
  let node = el;
  for (let depth = 0; depth < 4 && node; depth++) {
    let sib = node.previousElementSibling;
    for (let k = 0; sib && k < 3; k++, sib = sib.previousElementSibling) {
      if (sib.matches && sib.matches('input,select,textarea,button')) break;
      const t = norm(sib.innerText || sib.textContent);
      if (t && t.length <= 80) return t;
    }
    node = node.parentElement;
  }
  return '';
};
const labelOf = (el, kind) => {
  const strip = (s) => clip(String(s || '').replace(/\s*\*\s*$/, '').replace(/^\s*\*\s*/, ''), 80);
  const field = isField(kind || kindOf(el));
  if (!field) {
    const t = el.getAttribute('aria-label') || ownText(el) || (el.tagName === 'INPUT' ? el.value : '') || el.getAttribute('title') || el.getAttribute('alt') || (el.querySelector && (el.querySelector('img[alt]') || {}).alt) || '';
    if (norm(t)) return strip(t);
  }
  const lb = el.getAttribute('aria-labelledby');
  if (lb) { const t = textById(el, lb); if (norm(t)) return strip(t); }
  if (el.getAttribute('aria-label')) return strip(el.getAttribute('aria-label'));
  if (el.labels && el.labels.length) { const t = [...el.labels].map((l) => l.innerText || l.textContent).join(' '); if (norm(t)) return strip(t); }
  const wrap = el.closest && el.closest('label');
  if (wrap) { const t = norm(wrap.innerText || wrap.textContent); if (t) return strip(t); }
  const ff = el.closest && el.closest('mat-form-field,.mat-mdc-form-field,.form-group,.form-field,.field,.v-input,.MuiFormControl-root');
  if (ff) { const l = ff.querySelector('mat-label,label,.label,legend,.v-label'); if (l && norm(l.innerText || l.textContent)) return strip(l.innerText || l.textContent); }
  if (kind === 'checkbox' || kind === 'radio' || kind === 'switch') { const t = ownText(el); if (t) return strip(t); }
  const host = (kind === 'combobox' && el.closest && el.closest('[class*="-container"],[class*="__container"],.ng-select,.select2-container,.choices')) || el;
  const t = nearbyText(host) || el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('name') || el.getAttribute('formcontrolname') || (field ? '' : ownText(el));
  return strip(t);
};
const checkedOf = (el) => {
  if (el.tagName === 'INPUT') return !!el.checked;
  const inner = el.querySelector && el.querySelector('input[type="checkbox"],input[type="radio"]');
  if (inner) return !!inner.checked;
  const a = el.getAttribute('aria-checked') || el.getAttribute('aria-pressed');
  if (a) return a === 'true';
  return /\b(mat-mdc-checkbox-checked|mat-mdc-radio-checked|mat-checked|checked|active)\b/.test(el.className || '');
};
const valueOf = (el, kind) => {
  if (isSecret(el)) return null;
  if (kind === 'select') return el.selectedIndex >= 0 ? norm(el.options[el.selectedIndex].text) : '';
  if (kind === 'select*') {
    const v = el.querySelector('.mat-mdc-select-value-text,.mat-select-value-text,.ng-value-label,.ng-value,.select2-selection__rendered,[class*="singleValue"],[class*="single-value"]');
    if (v) return clip(v.innerText || v.textContent, 80);
    if ('value' in el && typeof el.value === 'string') return clip(el.value, 80);
    return '';
  }
  if (kind === 'checkbox' || kind === 'radio' || kind === 'switch') return checkedOf(el);
  if (kind === 'combobox') {
    const box = el.closest && el.closest('[class*="-container"],[class*="__container"],.ng-select,.select2-container,.choices,mat-form-field');
    const vals = box ? [...box.querySelectorAll('[class*="singleValue"],[class*="single-value"],[class*="multi-value__label"],[class*="multiValue"] > div:first-child,.ng-value-label,mat-chip,.mat-mdc-chip')].map((v) => norm(v.innerText)).filter(Boolean) : [];
    if (vals.length) return clip([...new Set(vals)].join(', '), 80);
  }
  if (el.isContentEditable) return clip(el.innerText, 80);
  if ('value' in el && typeof el.value === 'string' && isField(kind)) return clip(el.value, 80);
  return undefined;
};
const requiredOf = (el) => !!(el.required || el.getAttribute('aria-required') === 'true' || el.hasAttribute('required') ||
  (el.closest && el.closest('mat-form-field,.mat-mdc-form-field') && /\*/.test((el.closest('mat-form-field,.mat-mdc-form-field').querySelector('mat-label,label') || {}).textContent || '')));
const disabledOf = (el) => !!(el.disabled || el.getAttribute('aria-disabled') === 'true' || /\b(mat-mdc-button-disabled|disabled)\b/.test(typeof el.className === 'string' ? el.className : ''));
const invalidOf = (el) => el.getAttribute('aria-invalid') === 'true' || (typeof el.className === 'string' && /\bng-invalid\b/.test(el.className) && /\bng-touched\b/.test(el.className));

const isPointerClickable = (el) => {
  const cs = styleOf(el);
  if (cs.cursor !== 'pointer') return false;
  const p = el.parentElement;
  if (p && styleOf(p).cursor === 'pointer') return false;
  const t = norm(el.innerText || el.textContent);
  return t.length > 0 && t.length <= 160;
};

// ---- discovery
const discover = (maxEls) => {
  const picked = [], chosen = new Set();
  const underChosen = (el) => { for (let p = el.parentElement, d = 0; p && d < 12; p = p.parentElement, d++) if (chosen.has(p)) return true; return false; };
  for (const root of roots()) {
    const doc = root.ownerDocument || root;
    const walker = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
    for (let el = walker.nextNode(), i = 0; el && i < 15000; el = walker.nextNode(), i++) {
      const tag = el.tagName;
      if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'SVG' || tag === 'TEMPLATE') continue;
      let match = false;
      try { match = el.matches(ALL); } catch (e) {}
      const t = typeOf(el);
      if (tag === 'INPUT' && t === 'hidden') continue;
      if (!match) { if (!isVisible(el) || !isPointerClickable(el) || el.querySelector(ALL)) continue; }
      if (underChosen(el)) continue;
      const kind = kindOf(el);
      const vis = isVisible(el) || ((t === 'checkbox' || t === 'radio') && el.parentElement && isVisible(el.parentElement));
      if (!vis) continue;
      if (match && kind === 'clickable' && !norm(el.innerText || el.getAttribute('aria-label'))) continue;
      if (el.matches(CONTAINERS)) chosen.add(el);
      picked.push({ el, kind });
      if (picked.length >= maxEls * 2) break;
    }
  }
  return picked;
};

const HEADINGS = 'h1,h2,h3,h4,h5,h6,legend,[role="heading"],mat-card-title,.mat-mdc-card-title,mat-panel-title,.mat-expansion-panel-header-title,.section-title,.card-title,.card-header,.panel-title,.title,strong';
const anchorOf = (el) => { let a = el; for (let r = a.getRootNode(); r && r.host; r = a.getRootNode()) a = r.host; return a; };
const groupOf = (el, headings) => {
  if (el.ownerDocument !== document) return 'Embedded frame';
  el = anchorOf(el);
  const fs = el.closest && el.closest('fieldset');
  if (fs) { const lg = fs.querySelector('legend'); if (lg && norm(lg.innerText)) return clip(lg.innerText, 60); }
  let best = '';
  for (const h of headings) {
    if (h.el === el || h.el.contains(el)) continue;
    if (h.el.compareDocumentPosition(el) & Node.DOCUMENT_POSITION_FOLLOWING) best = h.text; else break;
  }
  const form = el.closest && el.closest('form');
  return best || (form ? 'Form' + (form.getAttribute('name') ? ' ' + form.getAttribute('name') : '') : '');
};

const describe = (el, kind) => {
  const id = idOf(el);
  const d = { id, kind, label: labelOf(el, kind) };
  const v = valueOf(el, kind);
  if (v === null) d.secret = true; else if (v !== undefined) d.value = v;
  if (isField(kind) && requiredOf(el)) d.required = true;
  if (disabledOf(el)) d.disabled = true;
  if (isField(kind) && invalidOf(el)) d.invalid = true;
  if (el.readOnly && isField(kind)) d.readonly = true;
  if (kind === 'radio' && el.name) d.group = el.name;
  if (kind === 'link' && el.href && !el.href.startsWith('javascript')) d.href = el.href.slice(0, 120);
  const ph = el.getAttribute('placeholder'); if (ph && ph !== d.label && isField(kind)) d.placeholder = clip(ph, 40);
  if (kind === 'select') {
    const opts = [...el.options].map((o) => norm(o.text)).filter(Boolean);
    d.options = opts.slice(0, 25); if (opts.length > 25) d.options.push('…+' + (opts.length - 25) + ' more (select_option by label)');
  }
  const r = el.getBoundingClientRect();
  if (r.bottom < 0 || r.top > winOf(el).innerHeight) d.offscreen = true;
  return d;
};
const line = (d) => {
  let s = '[' + d.id + '] ' + d.kind + ' "' + d.label + '"';
  if (d.secret) s += ' (secret)';
  else if (d.value !== undefined && d.value !== '') s += ' = ' + JSON.stringify(d.value);
  if (d.required) s += ' required';
  if (d.invalid) s += ' INVALID';
  if (d.disabled) s += ' disabled';
  if (d.readonly) s += ' readonly';
  if (d.placeholder) s += ' placeholder=' + JSON.stringify(d.placeholder);
  if (d.group) s += ' group=' + d.group;
  if (d.options) s += ' options: ' + d.options.join(' | ');
  if (d.href) s += ' -> ' + d.href;
  if (d.offscreen) s += ' (offscreen)';
  return s;
};

const ERRORS = 'mat-error,.mat-mdc-form-field-error,[role="alert"],.invalid-feedback,.error-message,.field-error,.error-text,.help-block.error,.text-danger,.ng-invalid.ng-touched + .error,simple-snack-bar,.mat-mdc-snack-bar-label,.toast-message,.swal2-html-container,.alert-danger,mat-dialog-container';
const errorsNow = () => [...new Set(qsa(ERRORS).filter(isVisible).map((e) => clip(e.innerText || e.textContent, 160)).filter(Boolean))].slice(0, 15);
const captcha = () => {
  const f = qsa('iframe').filter((i) => isVisible(i) && i.offsetWidth > 30 && i.offsetHeight > 30).map((i) => i.src || '').find((s) => /turnstile|challenges\.cloudflare|recaptcha|hcaptcha|captcha/i.test(s) && !/size=invisible/i.test(s));
  const w = qsa('ngx-turnstile,.cf-turnstile,.g-recaptcha,.h-captcha,[data-sitekey]').find(isVisible);
  return f || w ? 'A captcha widget is on the page (' + (f ? new URL(f).host : (w.tagName || '').toLowerCase()) + '). Ask the user to complete it in the browser, then wait_for or get_page.' : null;
};
const busy = () => qsa('[aria-busy="true"],mat-spinner,mat-progress-spinner,mat-progress-bar,.ngx-spinner-overlay,.spinner,.loading,.loader,.spinner-border,[class*="Spinner"]').some(isVisible);

// ---- waiting
const settle = async (quiet = 500, max = 5000) => {
  const start = Date.now();
  let lastChange = Date.now();
  const obs = [];
  try {
    for (const root of roots()) {
      const o = new MutationObserver(() => { lastChange = Date.now(); });
      o.observe(root, { subtree: true, childList: true, attributes: true, characterData: true });
      obs.push(o);
    }
  } catch (e) {}
  while (Date.now() - start < max) {
    await sleep(100);
    if (document.readyState === 'complete' && Date.now() - lastChange >= quiet && !busy()) break;
  }
  obs.forEach((o) => o.disconnect());
};

// ---- snapshots and diffs
const snapshot = (maxEls) => {
  const items = discover(maxEls).slice(0, maxEls).map((p) => ({ p, d: describe(p.el, p.kind) }));
  return { url: location.origin + location.pathname, title: document.title, items, errors: errorsNow() };
};
const BASE = 200;
const brief = (snap) => ({ url: snap.url, map: new Map(snap.items.map(({ d }) => [d.id, d])), errors: snap.errors });
const diff = (before, after) => {
  const ch = {};
  if (!before) return { note: 'No earlier read on this page; call get_page.' };
  if (before.url !== after.url) ch.url = after.url;
  const added = [], removed = [], changed = [];
  for (const [id, d] of after.map) {
    const o = before.map.get(id);
    if (!o) added.push(line(d));
    else if (o.value !== d.value || !!o.invalid !== !!d.invalid || !!o.disabled !== !!d.disabled || o.label !== d.label) changed.push(line(d));
  }
  for (const id of before.map.keys()) if (!after.map.has(id)) removed.push(id);
  if (added.length) ch.added = added.slice(0, 25).concat(added.length > 25 ? ['…+' + (added.length - 25) + ' more: get_page'] : []);
  if (removed.length) ch.removed = removed.length > 30 ? removed.length + ' elements' : removed;
  if (changed.length) ch.changed = changed.slice(0, 30);
  const newErr = after.errors.filter((e) => !before.errors.includes(e));
  if (newErr.length) ch.errors = newErr;
  const gone = before.errors.filter((e) => !after.errors.includes(e));
  if (gone.length) ch.errors_cleared = gone.length;
  return Object.keys(ch).length ? ch : { none: 'No visible change.' };
};
const observe = async (fn) => {
  if (!S.last) await settle(300, 3000);
  const before = S.last || brief(snapshot(BASE));
  const res = await fn();
  await settle(400, 4000);
  const after = brief(snapshot(BASE));
  S.last = after;
  res.changes = diff(before, after);
  return res;
};

// ---- page text: visible, de-duplicated, without nav/script noise
const pageText = () => {
  const lines = [], seen = new Set();
  for (const root of roots()) {
    const host = root.body || root;
    if (!host) continue;
    const raw = root === document ? (document.body ? document.body.innerText : '') : (host.innerText || host.textContent || '');
    for (let l of String(raw).split('\n')) {
      l = norm(l);
      if (!l || l.length < 2 || seen.has(l)) continue;
      seen.add(l); lines.push(l.length > 300 ? l.slice(0, 299) + '…' : l);
    }
  }
  return lines.join('\n');
};

// ---- targets
const find = (a) => {
  if (a.id !== undefined && a.id !== null && a.id !== '') return byId(String(a.id).replace(/^#/, '')) || null;
  if (a.selector) { const el = qsa(a.selector).find(isVisible) || qsa(a.selector)[0]; if (el) return el; }
  if (a.text || a.label) {
    const want = lower(a.label || a.text);
    const cands = discover(400).map((p) => p.el);
    const names = (e) => [labelOf(e), e.getAttribute('placeholder'), e.getAttribute('name'), e.getAttribute('formcontrolname'), e.id].map(lower);
    return cands.find((e) => names(e).includes(want)) || cands.find((e) => names(e).some((n) => n && n.includes(want))) || null;
  }
  return null;
};
const notFound = () => ({ ok: false, error: 'Element not found (ids change when the page re-renders). Call get_page.' });
const focusable = (el) => {
  if (el.matches('input,textarea,select,[contenteditable="true"],[contenteditable=""]')) return el;
  return (el.querySelector && el.querySelector('input:not([type="hidden"]),textarea,select,[contenteditable="true"]')) || el;
};

// ---- input simulation
const fire = (el, type, init = {}) => {
  const W = winOf(el);
  let ev;
  if (type.startsWith('pointer') && W.PointerEvent) ev = new W.PointerEvent(type, { bubbles: true, cancelable: true, composed: true, pointerId: 1, isPrimary: true, pointerType: 'touch', ...init });
  else if (type.startsWith('mouse') || type === 'click' || type === 'dblclick') ev = new W.MouseEvent(type, { bubbles: true, cancelable: true, composed: true, view: W, button: 0, ...init });
  else if (type.startsWith('key')) ev = new W.KeyboardEvent(type, { bubbles: true, cancelable: true, composed: true, ...init });
  else if (type === 'input' || type === 'beforeinput') ev = new W.InputEvent(type, { bubbles: true, cancelable: type === 'beforeinput', composed: true, ...init });
  else if (type === 'focus' || type === 'blur') ev = new W.FocusEvent(type, { bubbles: false, composed: true });
  else if (type === 'focusin' || type === 'focusout') ev = new W.FocusEvent(type, { bubbles: true, composed: true });
  else ev = new W.Event(type, { bubbles: true, cancelable: true, composed: true });
  return el.dispatchEvent(ev);
};
const clickAt = async (el) => {
  el.scrollIntoView({ block: 'center', inline: 'center' });
  await sleep(60);
  const r = el.getBoundingClientRect();
  const x = r.left + r.width / 2, y = r.top + r.height / 2;
  let target = el;
  try { const hit = (el.getRootNode().elementFromPoint ? el.getRootNode() : el.ownerDocument).elementFromPoint(x, y); if (hit && (el.contains(hit) || hit.contains(el))) target = hit; } catch (e) {}
  const pos = { clientX: x, clientY: y };
  fire(target, 'pointerover', pos); fire(target, 'pointerenter', pos); fire(target, 'mouseover', pos);
  fire(target, 'pointerdown', pos); fire(target, 'mousedown', pos);
  const f = focusable(el); if (f.focus) { try { f.focus({ preventScroll: true }); } catch (e) {} }
  fire(target, 'pointerup', pos); fire(target, 'mouseup', pos);
  if (typeof target.click === 'function' && target === el) target.click(); else fire(target, 'click', pos);
};
const nativeSet = (el, value) => {
  const W = winOf(el);
  const proto = el.tagName === 'TEXTAREA' ? W.HTMLTextAreaElement.prototype : el.tagName === 'SELECT' ? W.HTMLSelectElement.prototype : W.HTMLInputElement.prototype;
  const desc = Object.getOwnPropertyDescriptor(proto, 'value');
  if (desc && desc.set) desc.set.call(el, value); else el.value = value;
};
const keyInit = (key) => {
  const codes = { Enter: 13, Tab: 9, Escape: 27, Backspace: 8, ArrowDown: 40, ArrowUp: 38, ArrowLeft: 37, ArrowRight: 39, ' ': 32, Space: 32, Home: 36, End: 35 };
  const k = key === 'Space' ? ' ' : key;
  const kc = codes[key] || (k.length === 1 ? k.toUpperCase().charCodeAt(0) : 0);
  return { key: k, code: k.length === 1 ? (/[a-z]/i.test(k) ? 'Key' + k.toUpperCase() : /\d/.test(k) ? 'Digit' + k : '') : key, keyCode: kc, which: kc };
};
const typeInto = async (el, text, opts = {}) => {
  const f = focusable(el);
  if (isSecret(f))
    return { ok: false, error: 'Sensitive field. The user must complete this in the browser.' };
  if (f.disabled || f.readOnly) return { ok: false, error: 'Field is ' + (f.disabled ? 'disabled' : 'read-only') + (f.readOnly ? '; if it is a date or picker, use set_date or select_option' : '') + '.' };
  f.scrollIntoView({ block: 'center' });
  try { f.focus({ preventScroll: true }); } catch (e) {}
  fire(f, 'focus'); fire(f, 'focusin');
  if (f.isContentEditable) {
    f.textContent = '';
    for (const ch of String(text)) { fire(f, 'keydown', keyInit(ch)); f.textContent += ch; fire(f, 'input', { data: ch, inputType: 'insertText' }); fire(f, 'keyup', keyInit(ch)); }
  } else if ('value' in f) {
    if (opts.whole) { try { f.select(); } catch (e) {} nativeSet(f, String(text)); fire(f, 'input', { data: String(text), inputType: 'insertReplacementText' }); text = ''; }
    else if (opts.clear !== false) { nativeSet(f, ''); fire(f, 'input', { inputType: 'deleteContentBackward' }); }
    const chars = [...String(text)];
    if (opts.whole) { /* done above */ }
    else if (chars.length <= 80) {
      for (const ch of chars) {
        fire(f, 'keydown', keyInit(ch)); fire(f, 'keypress', keyInit(ch)); fire(f, 'beforeinput', { data: ch, inputType: 'insertText' });
        nativeSet(f, (f.value || '') + ch);
        fire(f, 'input', { data: ch, inputType: 'insertText' }); fire(f, 'keyup', keyInit(ch));
      }
    } else { nativeSet(f, (f.value || '') + text); fire(f, 'input', { data: text, inputType: 'insertText' }); }
  } else return { ok: false, error: 'Not a text field.' };
  fire(f, 'change');
  if (opts.blur !== false) { fire(f, 'blur'); fire(f, 'focusout'); try { f.blur(); } catch (e) {} }
  return { ok: true, value: isSecret(f) ? undefined : clip(f.value !== undefined ? f.value : f.innerText, 80) };
};

// ---- options (native and custom dropdowns)
const OPTIONS = '[role="option"],mat-option,.mat-mdc-option,.ng-option,.select2-results__option,.choices__item--choice,.v-list-item,[class*="option"][id*="option"],li[data-value]';
const visibleOptions = () => qsa(OPTIONS).filter(isVisible).filter((o) => !/disabled/.test(o.className || '') && o.getAttribute('aria-disabled') !== 'true');
const pick = (opts, want) => {
  const w = lower(want);
  const txt = (o) => lower(o.innerText || o.textContent);
  return opts.find((o) => txt(o) === w || lower(o.getAttribute('data-value') || o.getAttribute('value')) === w) ||
    opts.find((o) => txt(o).startsWith(w)) || opts.find((o) => txt(o).includes(w)) || null;
};
const waitOptions = async (ms = 2500) => { const end = Date.now() + ms; let o = []; while (Date.now() < end) { o = visibleOptions(); if (o.length) break; await sleep(100); } return o; };
const selectOption = async (el, want) => {
  if (!want) return { ok: false, error: 'select_option needs value or label.' };
  if (el.tagName === 'SELECT') {
    const opts = [...el.options];
    const w = lower(want);
    const o = opts.find((x) => lower(x.text) === w || lower(x.value) === w) || opts.find((x) => lower(x.text).startsWith(w)) || opts.find((x) => lower(x.text).includes(w));
    if (!o) return { ok: false, error: 'No such option.', options: opts.map((x) => norm(x.text)).slice(0, 60) };
    try { el.focus(); } catch (e) {}
    nativeSet(el, o.value); o.selected = true;
    fire(el, 'input'); fire(el, 'change'); fire(el, 'blur');
    return { ok: true, selected: norm(o.text) };
  }
  // custom: open it, filter if it has a search box, click the match
  const input = el.matches('input') ? el : el.querySelector('input:not([type="hidden"])');
  await clickAt(el);
  let opts = await waitOptions();
  if (input && !input.readOnly && (!opts.length || !pick(opts, want))) {
    await typeInto(input, want, { blur: false });
    await sleep(300);
    opts = await waitOptions();
  }
  let o = pick(opts, want);
  if (!o && opts.length) {
    // long virtual lists: scroll the panel looking for it
    const panel = opts[0].closest('[role="listbox"],.mat-mdc-select-panel,.ng-dropdown-panel-items,.cdk-overlay-pane') || opts[0].parentElement;
    for (let i = 0; i < 40 && !o && panel; i++) { panel.scrollTop += panel.clientHeight || 200; await sleep(80); o = pick(visibleOptions(), want); }
  }
  if (!o) {
    const names = visibleOptions().map((x) => clip(x.innerText || x.textContent, 50)).slice(0, 50);
    fire(document.activeElement || document.body, 'keydown', keyInit('Escape'));
    return { ok: false, error: 'Option not found.', options_seen: names };
  }
  await clickAt(o);
  await sleep(150);
  return { ok: true, selected: clip(o.innerText || o.textContent, 60), now: valueOf(el, kindOf(el)) };
};

// ---- dates
const MONTHS = ['january', 'february', 'march', 'april', 'may', 'june', 'july', 'august', 'september', 'october', 'november', 'december'];
const parseDate = (s) => {
  s = norm(s);
  let m = s.match(/^(\d{4})-(\d{1,2})-(\d{1,2})/); if (m) return { y: +m[1], m: +m[2], d: +m[3] };
  m = s.match(/^(\d{1,2})[\/.\-](\d{1,2})[\/.\-](\d{4})$/); if (m) return { y: +m[3], m: +m[2], d: +m[1] };
  const t = Date.parse(s); if (!isNaN(t)) { const dt = new Date(t); return { y: dt.getFullYear(), m: dt.getMonth() + 1, d: dt.getDate() }; }
  return null;
};
const pad = (n) => String(n).padStart(2, '0');
const MON3 = (m) => MONTHS[m - 1].slice(0, 1).toUpperCase() + MONTHS[m - 1].slice(1, 3);
const formatFor = (el, dt) => {
  const cur = norm(el.value);
  if (/^\d{1,2} [A-Za-z]{3,} \d{4}$/.test(cur)) return pad(dt.d) + ' ' + MON3(dt.m) + ' ' + dt.y;
  if (/^[A-Za-z]{4,} \d{1,2}, \d{4}$/.test(cur)) return MONTHS[dt.m - 1][0].toUpperCase() + MONTHS[dt.m - 1].slice(1) + ' ' + dt.d + ', ' + dt.y;
  if (/^[A-Za-z]{3}\.? \d{1,2}, \d{4}$/.test(cur)) return MON3(dt.m) + ' ' + dt.d + ', ' + dt.y;
  if (/^\d{4}-\d{2}-\d{2}$/.test(cur)) return dt.y + '-' + pad(dt.m) + '-' + pad(dt.d);
  const hint = lower((el.getAttribute('placeholder') || '') + ' ' + labelOf(el, 'date'));
  if (/mm\s*\/\s*dd/.test(hint)) return pad(dt.m) + '/' + pad(dt.d) + '/' + dt.y;
  if (/yyyy\s*[-\/]\s*mm/.test(hint)) return dt.y + '-' + pad(dt.m) + '-' + pad(dt.d);
  if (/dd\s*-\s*mm/.test(hint)) return pad(dt.d) + '-' + pad(dt.m) + '-' + dt.y;
  if (/dd\s*\.\s*mm/.test(hint)) return pad(dt.d) + '.' + pad(dt.m) + '.' + dt.y;
  const seen = qsa('input').map((i) => norm(i.value)).map((v) => v.match(/^(\d{1,2})\/(\d{1,2})\/\d{4}$/)).filter(Boolean);
  const us = seen.some((m) => +m[2] > 12) || (!seen.some((m) => +m[1] > 12) && /^en-us/i.test(navigator.language) && !/dd\s*\/\s*mm/.test(hint));
  return us ? pad(dt.m) + '/' + pad(dt.d) + '/' + dt.y : pad(dt.d) + '/' + pad(dt.m) + '/' + dt.y;
};
const calendarPick = async (el, dt) => {
  // open the picker: a toggle next to the field, else the field itself
  const ff = el.closest('mat-form-field,.mat-mdc-form-field,.input-group,.form-group,.field') || el.parentElement;
  const toggle = ff && ff.querySelector('mat-datepicker-toggle button,[aria-label*="calendar" i],[aria-label*="date" i] button,button[class*="calendar"],button[class*="date"]');
  const before = new Set(qsa('.cdk-overlay-pane,[role="dialog"],.mat-datepicker-content,.react-datepicker-popper,.react-datepicker__portal,.flatpickr-calendar.open,.datepicker-dropdown,.ui-datepicker,[class*="picker-popup"],[class*="datepicker-popup"]'));
  await clickAt(toggle || el);
  await sleep(400);
  // scope to the popup that just opened, so inline calendars elsewhere on the page are ignored
  const scope = qsa('.cdk-overlay-pane,[role="dialog"],.mat-datepicker-content,.react-datepicker-popper,.react-datepicker__portal,.flatpickr-calendar.open,.datepicker-dropdown,.ui-datepicker,[class*="picker-popup"],[class*="datepicker-popup"]').filter((p) => !before.has(p) && (p.innerText || '').trim()).pop() || null;
  const Q = (sel) => scope ? [...scope.querySelectorAll(sel)] : qsa(sel);
  const longs = [MONTHS[dt.m - 1] + ' ' + dt.d + ', ' + dt.y, dt.d + ' ' + MONTHS[dt.m - 1] + ' ' + dt.y];
  const byLabel = () => Q('[aria-label]').filter((c) => scope || isVisible(c)).find((c) => longs.includes(lower(c.getAttribute('aria-label'))));
  let cell = byLabel();
  if (!cell) {
    const sels = Q('select').filter(isVisible).filter((s) => s !== el);
    const ys = sels.find((s) => [...s.options].some((o) => norm(o.text) === String(dt.y)));
    const ms = sels.find((s) => s !== ys && [...s.options].filter((o) => MONTHS.some((m) => lower(o.text).startsWith(m.slice(0, 3)))).length >= 12);
    if (ys) { await selectOption(ys, String(dt.y)); await sleep(150); }
    if (ms) { await selectOption(ms, MONTHS[dt.m - 1]); await sleep(150); }
    if (ys || ms) {
      cell = byLabel() || Q('[role="option"],[role="gridcell"],td,.react-datepicker__day,.flatpickr-day,.day').filter(isVisible)
        .find((c) => norm(c.innerText) === String(dt.d) && !/(outside|other|prev|next|disabled|old|new)/i.test(c.className || ''));
    }
  }
  const period = Q('.mat-calendar-period-button').find(isVisible);
  if (!cell && period) {
    await clickAt(period); await sleep(250); // multi-year view
    for (let i = 0; i < 12; i++) {
      const y = Q('.mat-calendar-body-cell').filter(isVisible).find((c) => norm(c.innerText) === String(dt.y));
      if (y) { await clickAt(y); break; }
      const yrs = Q('.mat-calendar-body-cell').filter(isVisible).map((c) => +norm(c.innerText)).filter(Boolean);
      const nav = Q(dt.y < Math.min(...yrs) ? '.mat-calendar-previous-button' : '.mat-calendar-next-button').find(isVisible);
      if (!nav) break; await clickAt(nav); await sleep(150);
    }
    await sleep(250);
    const mon = Q('.mat-calendar-body-cell').filter(isVisible).find((c) => lower(c.innerText).startsWith(MONTHS[dt.m - 1].slice(0, 3)) || lower(c.getAttribute('aria-label')).startsWith(MONTHS[dt.m - 1]));
    if (mon) { await clickAt(mon); await sleep(250); }
    cell = byLabel() || Q('.mat-calendar-body-cell').filter(isVisible).find((c) => norm(c.innerText) === String(dt.d));
  }
  if (!cell) {
    // generic month grid: step months until the label matches (up to 5 years either way)
    for (let i = 0; i < 60 && !cell; i++) {
      const header = lower(Q('[aria-live],.datepicker-switch,.flatpickr-current-month,.react-datepicker__current-month,.ui-datepicker-title').filter(isVisible).map((h) => h.innerText).join(' '));
      if (header.includes(MONTHS[dt.m - 1]) && header.includes(String(dt.y))) { cell = Q('td,button,[role="gridcell"],.flatpickr-day,.react-datepicker__day').filter(isVisible).find((c) => norm(c.innerText) === String(dt.d) && !/(prev|next|other|outside|disabled)/i.test(c.className || '')); break; }
      const ym = (header.match(/(\d{4})/) || [])[1];
      const mi = MONTHS.findIndex((m) => header.includes(m) || header.includes(m.slice(0, 3)));
      const forward = !ym || mi < 0 ? true : (dt.y * 12 + dt.m) > (+ym * 12 + mi + 1);
      const nav = Q(forward ? '[aria-label*="next" i],.next,.flatpickr-next-month,.react-datepicker__navigation--next' : '[aria-label*="prev" i],.prev,.flatpickr-prev-month,.react-datepicker__navigation--previous').find(isVisible);
      if (!nav) break; await clickAt(nav); await sleep(120);
    }
  }
  if (!cell) return false;
  await clickAt(cell); await sleep(250);
  // pickers with action buttons commit on Apply / OK / Done
  const apply = Q('.mat-datepicker-actions button,.cdk-overlay-pane button,[class*="picker"] button,[class*="calendar"] button,[role="dialog"] button').filter(isVisible)
    .find((b) => /^(apply|ok|done|select|confirm|set|choose)$/i.test(norm(b.innerText)));
  if (apply) { await clickAt(apply); await sleep(250); }
  return true;
};
const setDate = async (el, raw, picker) => {
  const dt = parseDate(raw);
  if (!dt) return { ok: false, error: 'set_date needs a date like 2027-01-31.' };
  const f = focusable(el);
  if (f.disabled || f.getAttribute('aria-disabled') === 'true') return { ok: false, error: 'That date field is disabled.' };
  if (f.tagName === 'INPUT' && ['date', 'datetime-local', 'month'].includes(typeOf(f))) {
    nativeSet(f, typeOf(f) === 'month' ? dt.y + '-' + pad(dt.m) : dt.y + '-' + pad(dt.m) + '-' + pad(dt.d));
    fire(f, 'input'); fire(f, 'change'); fire(f, 'blur');
    return { ok: true, value: f.value, method: 'native date input' };
  }
  if (f.tagName === 'INPUT' && !f.readOnly && !picker) {
    const first = formatFor(f, dt);
    const swap = first.replace(/^(\d{2})([\/.\-])(\d{2})\2(\d{4})$/, '$3$2$1$2$4');
    const bad = () => !norm(f.value) || invalidOf(f) || !!(f.closest && f.closest('.mat-form-field-invalid,.mat-mdc-form-field-invalid,.is-invalid,.has-error'));
    for (const text of swap !== first && dt.d <= 12 ? [first] : swap !== first ? [first, swap] : [first]) {
      await typeInto(f, text, { whole: true });
      await sleep(300);
      if (!bad()) return { ok: true, value: f.value, method: 'typed ' + text };
    }
  }
  const picked = await calendarPick(f, dt);
  await sleep(200);
  const v = valueOf(f, kindOf(f));
  const ok = picked && norm(v).length > 0;
  if (!ok) fire(document.activeElement || document.body, 'keydown', keyInit('Escape'));
  return ok ? { ok: true, value: valueOf(f, kindOf(f)), method: 'date picker' } : { ok: false, error: 'Could not set the date by typing or with the date picker. Ask the user to pick it.', value: valueOf(f, kindOf(f)) };
};

// ---- dispatch
const HB = async (name, a) => {
  a = a || {};
  switch (name) {
    case 'get_page': case 'read': {
      await settle(500, 5000);
      const maxEls = Math.min(+a.max_elements || 150, 300), maxText = Math.min(+a.max_text || 3500, 12000), start = Math.max(0, +a.start || 0);
      const snap = snapshot(Math.max(BASE, maxEls));
      S.last = brief(snap);
      const more = Math.max(0, snap.items.length - maxEls);
      snap.items = snap.items.slice(0, maxEls);
      const headings = qsa(HEADINGS).filter((h) => h.ownerDocument === document && isVisible(h)).map((h) => ({ el: anchorOf(h), text: clip(h.innerText, 60) })).filter((h) => h.text && h.text.length > 1)
        .sort((x, y) => (x.el.compareDocumentPosition(y.el) & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1));
      const groups = []; let cur = null;
      for (const { p, d } of snap.items) {
        const g = groupOf(p.el, headings) || 'Page';
        if (!cur || cur.name !== g) { cur = { name: g, lines: [] }; groups.push(cur); }
        cur.lines.push(line(d));
      }
      const text = pageText();
      const out = { ok: true, url: snap.url, title: snap.title, elements: groups.map((g) => '## ' + g.name + '\n' + g.lines.join('\n')).join('\n') + (more ? '\n…' + more + ' more elements (get_page with max_elements)' : ''),
        text: text.slice(start, start + maxText), text_start: start, text_total: text.length };
      if (snap.errors.length) out.errors = snap.errors;
      const c = captcha(); if (c) out.captcha = c;
      if (busy()) out.note = 'The page still shows a spinner; wait_for something or get_page again.';
      return out;
    }
    case 'changes': {
      const after = brief(snapshot(BASE));
      const res = { ok: true, url: location.origin + location.pathname, title: document.title, changes: diff(S.last, after) };
      S.last = after; return res;
    }
    case 'click': return observe(async () => { const el = find(a); if (!el) return notFound(); const l = labelOf(el); if (disabledOf(el)) { const cap = captcha(); return { ok: false, error: 'That element is disabled.' + (cap ? ' ' + cap : ' Fill the required fields first.'), label: l }; } await clickAt(el); return { ok: true, clicked: l }; });
    case 'type': return observe(async () => { const el = find(a); if (!el) return notFound(); return typeInto(el, a.text == null ? '' : String(a.text), { clear: a.clear !== false }); });
    case 'select_option': case 'select': return observe(async () => { const el = find(a); if (!el) return notFound(); return selectOption(el, a.value != null ? String(a.value) : a.option != null ? String(a.option) : a.label_option); });
    case 'set_date': return observe(async () => { const el = find(a); if (!el) return notFound(); return setDate(el, String(a.date || a.value || ''), !!a.picker); });
    case 'check': case 'uncheck': return observe(async () => {
      const el = find(a); if (!el) return notFound();
      const want = name === 'check' ? (a.checked !== false) : false;
      if (checkedOf(el) !== want) await clickAt(el.matches('input') && !isVisible(el) && el.parentElement ? el.closest('label,mat-checkbox,mat-radio-button') || el.parentElement : el);
      await sleep(100);
      return { ok: checkedOf(el) === want, checked: checkedOf(el) };
    });
    case 'press_key': return observe(async () => {
      const key = String(a.key || 'Enter');
      const el = (a.id != null || a.selector) ? find(a) : (document.activeElement && document.activeElement !== document.body ? document.activeElement : document.body);
      if (!el) return notFound();
      if (el.focus) { try { el.focus({ preventScroll: true }); } catch (e) {} }
      const init = keyInit(key);
      const go = fire(el, 'keydown', init);
      if (key === 'Enter' && go) fire(el, 'keypress', init);
      fire(el, 'keyup', init);
      if (key === 'Tab' && go) {
        const all = qsa('input:not([type="hidden"]),select,textarea,button,a[href],[tabindex]:not([tabindex="-1"])').filter(isVisible).filter((x) => !x.disabled);
        const i = all.indexOf(el); const next = all[(i + (a.shift ? -1 : 1) + all.length) % all.length];
        fire(el, 'blur'); fire(el, 'focusout'); if (next && next.focus) next.focus();
      }
      return { ok: true, key };
    });
    case 'submit': return observe(async () => {
      const el = find(a) || document.activeElement;
      const form = el ? (el.tagName === 'FORM' ? el : el.form || (el.closest && el.closest('form'))) : null;
      if (form) { if (form.requestSubmit) form.requestSubmit(); else form.submit(); return { ok: true }; }
      return { ok: false, error: 'No form here. Click the page\'s own submit / next button instead.' };
    });
    case 'scroll': return observe(async () => {
      const el = (a.id != null || a.selector) ? find(a) : null;
      if (el) el.scrollIntoView({ block: 'center' });
      else if (a.to === 'top') window.scrollTo(0, 0);
      else if (a.to === 'bottom') window.scrollTo(0, document.documentElement.scrollHeight);
      else window.scrollBy(0, a.dy != null ? +a.dy : Math.round(innerHeight * 0.8));
      return { ok: true, scroll_y: Math.round(scrollY), page_height: document.documentElement.scrollHeight };
    });
    case 'wait_for': {
      const timeout = Math.min(+a.timeout_ms || +a.timeout * 1000 || 8000, 20000);
      const end = Date.now() + timeout; const want = lower(a.text);
      const gone = !!a.gone;
      while (Date.now() < end) {
        let hit = false;
        if (a.selector) hit = qsa(a.selector).some(isVisible);
        else if (want) hit = lower(pageText()).includes(want);
        if (hit !== gone) { await settle(300, 2000); const r = { ok: true, found: !gone }; const after = brief(snapshot(BASE)); r.changes = diff(S.last, after); S.last = after; return r; }
        await sleep(200);
      }
      return { ok: false, error: 'Timed out after ' + timeout + ' ms.', url: location.origin + location.pathname };
    }
    default: return { ok: false, error: 'Unknown action ' + name + '.' };
  }
};
return JSON.stringify(await HB(name, args));
"""#
}

// MARK: - Views

/// A browser block in a reply, shown as compact log lines instead of JSON.
struct BrowserActionLog: View {
    let json: String

    var body: some View {
        let actions = BrowserProtocol.parse(json)
        VStack(alignment: .leading, spacing: 4) {
            if actions.isEmpty {
                Label("Browser", systemImage: "safari")
            } else {
                ForEach(Array(actions.enumerated()), id: \.offset) { _, a in
                    Label(BrowserProtocol.describe(a), systemImage: "safari")
                }
            }
        }
        .font(.caption)
        .foregroundStyle(Theme.textSecondary)
        .lineLimit(1)
    }
}

/// Above the composer: Hermes asked for the browser while control is off, or used up a run's steps.
struct BrowserAskCard: View {
    let ask: BrowserAgent.Ask
    let onAllow: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(ask == .permission ? "Allow Hermes to control the browser?" : "Hermes took \(BrowserProtocol.maxActionsPerLoop) browser steps",
                  systemImage: "safari")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(ask == .permission
                 ? "It can open pages, read them, and click, type and scroll in this chat's browser. It never sees passwords or cookies. Turn it off any time in the browser."
                 : "Paused so you can check what it's doing.")
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
            HStack(spacing: 8) {
                Button("Not now", action: onDismiss)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Theme.surfaceRaised, in: Capsule())
                    .foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 0)
                Button(ask == .permission ? "Allow" : "Continue", action: onAllow)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(Theme.textPrimary, in: Capsule())
                    .foregroundStyle(Theme.onPrimary)
            }
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Theme.strokeStrong))
    }
}
