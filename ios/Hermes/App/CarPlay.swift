import CarPlay
import UIKit

/// CarPlay (voice-based conversational app category, iOS 26.4+): a voice-first way to talk to a bot while
/// driving. The root list starts a conversation or switches bots; the conversation runs in the voice control
/// template (listening → thinking → speaking → listening again). Per Apple's CarPlay guidelines, replies are
/// spoken, not shown, and the audio session is held only while voice is in use. Browser control is off.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        MainActor.assumeIsolated { CarSession.shared.connect(interfaceController) }
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        MainActor.assumeIsolated { CarSession.shared.disconnect() }
    }
}

/// Added to each message sent from the car (BotChat.carMode; the app hides it, like the browser note).
enum CarProtocol {
    static let open = "<phone-car-mode>"
    static let close = "</phone-car-mode>"
    static let note = "\n\n\(open)(Sent by voice from CarPlay while driving. Reply in one to three short spoken sentences: no markdown, lists, tables, code or links. Don't use the phone browser.)\(close)"
}

@MainActor
final class CarSession: NSObject, CPInterfaceControllerDelegate {
    static let shared = CarSession()

    private enum Phase: String { case idle, listening, thinking, speaking, problem }

    private var interface: CPInterfaceController?
    private var voiceTemplate: CPVoiceControlTemplate?
    private var phase: Phase = .idle
    private weak var chat: BotChat?
    private var watchdog: Task<Void, Never>?
    private static let botKey = "car.botID"
    private var store: AppStore { AppStore.shared }

    // MARK: Scene

    func connect(_ ic: CPInterfaceController) {
        interface = ic
        ic.delegate = self
        ic.setRootTemplate(rootTemplate(), animated: false, completion: nil)
        Task {
            await prepare()
            refreshRoot()
            startConversation()          // voice is the primary modality on launch
        }
    }

    func disconnect() {
        endConversation()
        interface = nil
        voiceTemplate = nil
    }

    /// Launched from CarPlay alone, the phone UI (which connects machines) may not have run.
    private func prepare() async {
        if !store.machines.contains(where: \.isConnected) { await store.connectAll() }
        for m in store.machines where m.isConnected && m.bots.isEmpty { await m.loadBots() }
    }

    // MARK: Bots

    private var bots: [Bot] { store.machines.filter(\.isConnected).flatMap(\.bots) }

    private var currentBot: Bot? {
        let saved = UserDefaults.standard.string(forKey: Self.botKey)
        return bots.first { $0.id == saved }
            ?? store.chat.flatMap { c in bots.first { $0.id == c.bot.id } }
            ?? bots.first
    }

    private func label(for bot: Bot) -> String? {
        store.machines.count > 1 ? store.machine(bot.machineID)?.label : nil
    }

    // MARK: Root list

    private func rootTemplate() -> CPListTemplate {
        let t = CPListTemplate(title: "Hermes", sections: sections())
        t.emptyViewTitleVariants = ["Connecting to Hermes…"]
        return t
    }

    private func refreshRoot() {
        (interface?.rootTemplate as? CPListTemplate)?.updateSections(sections())
    }

    private func sections() -> [CPListSection] {
        let current = currentBot
        guard let current else { return [] }
        let talk = CPListItem(text: "Talk to \(current.displayName)", detailText: label(for: current), image: Self.symbol("mic.fill"))
        talk.handler = { [weak self] _, done in
            MainActor.assumeIsolated { self?.startConversation() }
            done()
        }
        var result = [CPListSection(items: [talk])]
        let others = bots.filter { $0.id != current.id }.prefix(Int(CPListTemplate.maximumItemCount) - 1)
        if !others.isEmpty {
            let items: [CPListItem] = others.map { bot in
                let item = CPListItem(text: bot.displayName, detailText: label(for: bot), image: Self.symbol("person.crop.circle"))
                item.handler = { [weak self] _, done in
                    MainActor.assumeIsolated {
                        UserDefaults.standard.set(bot.id, forKey: Self.botKey)
                        self?.refreshRoot()
                        self?.startConversation()
                    }
                    done()
                }
                return item
            }
            result.append(CPListSection(items: items, header: "Switch bot", sectionIndexTitle: nil))
        }
        return result
    }

    // MARK: Conversation

    private func startConversation() {
        guard interface != nil else { return }
        presentVoice()
        guard let bot = currentBot else {
            fail(store.anySignedIn ? "Hermes isn't connected right now." : "Hermes has no machine signed in yet.")
            return
        }
        store.openBotChat(bot)
        guard let c = store.chat, c.bot.id == bot.id else { fail("Couldn't open \(bot.displayName)."); return }
        c.carMode = true
        c.onReplyComplete = { [weak self] reply, error in self?.replied(reply, error: error) }
        chat = c
        Task { await listen() }
    }

    private func listen() async {
        let v = Voice.shared
        v.carAudio = true
        v.stopSpeaking()
        show(.listening)
        await v.startListening(autoStopAfterPause: true, partial: { _ in }, finished: { [weak self] text in
            self?.heard(text)
        })
        if !v.isListening, phase == .listening { fail(v.error ?? "The microphone isn't available.") }
    }

    private func heard(_ text: String) {
        guard phase == .listening else { return }
        guard !text.isEmpty, let chat else { idle(); return }
        show(.thinking)
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(180))
            guard !Task.isCancelled, let self, self.phase == .thinking else { return }
            self.fail("Hermes is taking a long time. The reply will be in the chat.")
        }
        Task { await chat.send(text) }
    }

    private func replied(_ reply: String, error: String?) {
        guard phase == .thinking else { return }
        watchdog?.cancel()
        let spoken = Self.speakable(reply)
        guard !spoken.isEmpty else { fail(error.map { "Hermes hit an error: \($0)" } ?? "Hermes didn't reply."); return }
        show(.speaking)
        Voice.shared.speak(spoken) { [weak self] in
            guard let self, self.phase == .speaking else { return }
            Task { await self.listen() }     // follow-up; silence ends the conversation
        }
    }

    private func fail(_ message: String) {
        watchdog?.cancel()
        show(.problem)
        Voice.shared.carAudio = true
        Voice.shared.speak(message) { [weak self] in self?.idle() }
    }

    /// Stops listening / speaking and gives the audio back to the car (radio, music resume).
    private func idle() {
        watchdog?.cancel()
        let v = Voice.shared
        if v.isListening { v.stopListening() }
        v.stopSpeaking()
        v.releaseAudio()
        show(.idle)
        if #unavailable(iOS 26.4) { interface?.dismissTemplate(animated: true, completion: nil) }
    }

    private func stopReply() {
        if phase == .thinking, let chat { Task { await chat.stop() } }
        idle()
    }

    private func endConversation() {
        idle()
        Voice.shared.carAudio = false
        chat?.carMode = false
        chat?.onReplyComplete = nil
        chat = nil
    }

    // MARK: Voice control template

    private func presentVoice() {
        guard let interface else { return }
        if let t = voiceTemplate, interface.presentedTemplate === t { return }
        let t = makeVoiceTemplate()
        voiceTemplate = t
        phase = .idle
        interface.presentTemplate(t, animated: true) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.voiceTemplate?.activateVoiceControlState(withIdentifier: self.phase.rawValue)
            }
        }
    }

    private func show(_ p: Phase) {
        phase = p
        voiceTemplate?.activateVoiceControlState(withIdentifier: p.rawValue)
    }

    private func makeVoiceTemplate() -> CPVoiceControlTemplate {
        let name = currentBot?.displayName ?? "Hermes"
        func state(_ p: Phase, _ titles: [String], _ symbol: String, repeats: Bool, button: (String, () -> Void)?) -> CPVoiceControlState {
            let s = CPVoiceControlState(identifier: p.rawValue, titleVariants: titles, image: Self.symbol(symbol, size: 96), repeats: repeats)
            // actionButtons ships in the iOS 26.4 CarPlay additions; the member
            // only exists in Xcode 27+ SDKs, so gate the symbol too.
#if compiler(>=6.4)
            if #available(iOS 26.4, *), let (icon, action) = button, let image = Self.symbol(icon) {
                s.actionButtons = [CPButton(image: image) { _ in MainActor.assumeIsolated { action() } }]
            }
#else
            _ = button
#endif
            return s
        }
        let states = [
            state(.idle, ["Tap the mic to talk to \(name)", "Tap the mic to talk"], "mic.circle", repeats: false,
                  button: ("mic.fill", { [weak self] in Task { await self?.listen() } })),
            state(.listening, ["Listening…"], "waveform", repeats: true,
                  button: ("stop.fill", { Voice.shared.stopListening() })),
            state(.thinking, ["\(name) is thinking…", "Thinking…"], "ellipsis.bubble", repeats: true,
                  button: ("xmark", { [weak self] in self?.stopReply() })),
            state(.speaking, ["\(name) is speaking", "Speaking"], "speaker.wave.2", repeats: true,
                  button: ("stop.fill", { [weak self] in self?.idle() })),
            state(.problem, ["Something went wrong", "Problem"], "exclamationmark.triangle", repeats: false,
                  button: ("mic.fill", { [weak self] in Task { await self?.listen() } })),
        ]
        let t = CPVoiceControlTemplate(voiceControlStates: states)
#if compiler(>=6.4)
        if #available(iOS 26.4, *) {
            t.leadingNavigationBarButtons = [CPBarButton(title: "Done") { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.endConversation()
                    self?.interface?.dismissTemplate(animated: true, completion: nil)
                }
            }]
        }
#endif
        return t
    }

    // MARK: CPInterfaceControllerDelegate

    nonisolated func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        MainActor.assumeIsolated {
            guard aTemplate === voiceTemplate else { return }
            voiceTemplate = nil
            endConversation()
        }
    }

    // MARK: Helpers

    private static func symbol(_ name: String, size: CGFloat = 24) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .regular))?
            .withTintColor(.systemBlue, renderingMode: .alwaysOriginal)
    }

    /// The reply as speech: plain text, without the browser block, capped to about a minute of talking.
    static func speakable(_ reply: String) -> String {
        var s = Voice.plain(BrowserProtocol.strip(reply))
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard s.count > 900 else { return s }
        let head = String(s.prefix(900))
        let cut = head.lastIndex(where: { ".!?".contains($0) }).map { head[...$0] } ?? Substring(head)
        return cut + " The full reply is in the chat."
    }
}
