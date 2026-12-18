import Foundation
import AVFoundation
import Speech
import Observation
import OSLog

/// On-device voice: dictation into the composer, read-aloud for replies, and a
/// hands-free conversation mode (listen → send on a pause → speak the reply →
/// listen again). The gateway's own `voice.*` RPCs drive the *server's*
/// microphone and speakers, so the phone keeps audio local.
@MainActor
@Observable
final class Voice: NSObject {
    static let shared = Voice()

    var isListening = false
    private(set) var isStarting = false
    var isSpeaking = false
    var transcript = ""
    var conversationMode = false
    /// CarPlay: play-and-record, default mode, no mixing or ducking, released after each conversation.
    var carAudio = false
    var readAloud = UserDefaults.standard.bool(forKey: "readAloud") {
        didSet { UserDefaults.standard.set(readAloud, forKey: "readAloud") }
    }
    var error: String?

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var captureRoute: InputRoute?
    @ObservationIgnored private var sessionActive = false
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private let recognizer = SFSpeechRecognizer()
    @ObservationIgnored private var synth = AVSpeechSynthesizer()
    @ObservationIgnored private var utterance: AVSpeechUtterance?
    @ObservationIgnored private var silenceTimer: Timer?
    @ObservationIgnored private var onFinished: ((String) -> Void)?
    @ObservationIgnored private var onSpokenDone: (() -> Void)?

    override init() {
        super.init()
        synth.delegate = self
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(routeChanged(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(mediaReset(_:)), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        center.addObserver(self, selector: #selector(graphChanged(_:)), name: .AVAudioEngineConfigurationChange, object: nil)
    }

    private struct InputRoute: Equatable {
        let inputs: [String]
        let rate: Double
        let channels: Int
        init(_ session: AVAudioSession) {
            inputs = session.currentRoute.inputs.map(\.uid)
            rate = session.sampleRate
            channels = session.inputNumberOfChannels
        }
        var usable: Bool { !inputs.isEmpty && rate.isFinite && rate > 0 && channels > 0 }
    }

    private static let log = Logger(subsystem: "app.mesher.voice", category: "audio")

    @objc nonisolated private func routeChanged(_ note: Notification) {
        Task { @MainActor [weak self] in
            guard let self, self.isListening, let route = self.captureRoute,
                  route != InputRoute(AVAudioSession.sharedInstance()) else { return }
            self.failListening("Your microphone changed. Check your draft and tap the microphone to try again.")
        }
    }

    @objc nonisolated private func graphChanged(_ note: Notification) {
        guard let changed = note.object as? AVAudioEngine else { return }
        Task { @MainActor [weak self] in
            guard let self, self.engine === changed, self.isListening, !changed.isRunning else { return }
            self.failListening("The audio engine stopped. Check your draft and try again.")
        }
    }

    @objc nonisolated private func interrupted(_ note: Notification) {
        guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              type == AVAudioSession.InterruptionType.began.rawValue else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isListening || self.isStarting || self.isSpeaking || self.conversationMode else { return }
            self.failListening("Voice was interrupted. Tap the microphone to start again.")
            self.stopSpeaking()
        }
    }

    @objc nonisolated private func mediaReset(_ note: Notification) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let active = self.isListening || self.isStarting || self.isSpeaking || self.conversationMode
            self.cancelListening()
            self.stopSpeaking()
            self.synth = AVSpeechSynthesizer()
            self.synth.delegate = self
            if active { self.error = "Audio services restarted. Tap the microphone to try again." }
        }
    }

    // MARK: Listening

    func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        return speech && mic
    }

    /// Starts dictation. `partial` streams text; `finished` fires after a pause
    /// (auto-stop) or when `stopListening()` is called.
    private var listenGeneration = 0

    func startListening(autoStopAfterPause: Bool, partial: @escaping (String) -> Void, finished: @escaping (String) -> Void) async {
        guard !isListening && !isStarting else { return }
        stopSpeaking()
        listenGeneration += 1
        let attempt = listenGeneration
        isStarting = true
        error = nil
        let granted = await requestPermissions()
        guard attempt == listenGeneration else { return }
        guard granted else {
            failListening("Allow Microphone and Speech Recognition for Hermes in Settings.")
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            failListening("Speech recognition isn't available right now.")
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            // The older spelling keeps CI SDKs compatible and selects the same HFP option.
            if carAudio {
                try session.setCategory(.playAndRecord, mode: .default, options: [])
            } else {
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker, .allowBluetooth])
            }
            try session.setActive(true)
            sessionActive = true
            let route = InputRoute(session)
            let types = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")
            Self.log.info("Input types: \(types, privacy: .public), rate: \(route.rate, privacy: .public), channels: \(route.channels, privacy: .public)")
            guard session.isInputAvailable, route.usable else {
                failListening("No usable microphone is available. Check your audio connection and try again.")
                return
            }

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }

            // Each attempt uses a new graph. The Objective-C boundary validates
            // both formats and catches exceptions from tap installation/start.
            let freshEngine = AVAudioEngine()
            if let failure = HMStartMicrophone(freshEngine, req) {
                failListening(failure)
                return
            }
            engine = freshEngine // Only store graphs with a successfully installed tap.
            request = req
            guard route == InputRoute(session) else {
                failListening("The microphone changed while starting. Try again.")
                return
            }
            captureRoute = route
            transcript = ""
            onFinished = finished
            isStarting = false
            isListening = true

            task = recognizer.recognitionTask(with: req) { [weak self] result, err in
                Task { @MainActor in
                    guard let self, attempt == self.listenGeneration, self.isListening else { return }
                    if err != nil {
                        self.failListening("Speech recognition stopped. Check your draft before sending.")
                        return
                    }
                    if let result {
                        self.transcript = result.bestTranscription.formattedString
                        partial(self.transcript)
                        if autoStopAfterPause { self.armSilenceTimer() }
                        if result.isFinal { self.finishListening() }
                    }
                }
            }
            Haptics.soft()
        } catch {
            Self.log.error("Audio startup failed: \(error.localizedDescription, privacy: .private)")
            failListening("Couldn't start voice recognition. Check your microphone and try again.")
        }
    }

    func stopListening() {
        if isStarting { cancelListening() }
        else { finishListening() }
    }

    func cancelListening() {
        listenGeneration += 1
        conversationMode = false
        isStarting = false
        isListening = false
        onFinished = nil
        teardownAudio()
    }

    private func failListening(_ message: String) {
        cancelListening()
        error = message
    }

    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        let attempt = listenGeneration
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in
            Task { @MainActor in if self?.listenGeneration == attempt { self?.finishListening() } }
        }
    }

    private func finishListening() {
        guard isListening else { return }
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let done = onFinished
        onFinished = nil
        listenGeneration += 1
        isListening = false
        teardownAudio()
        done?(text)
    }

    private func teardownAudio() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        let previous = engine
        engine = nil
        captureRoute = nil
        if let previous { HMStopMicrophone(previous) }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        if !isSpeaking { deactivateAudio() }
    }

    private func deactivateAudio() {
        guard sessionActive else { return }
        sessionActive = false
        do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        catch { Self.log.error("Audio deactivation failed: \(error.localizedDescription, privacy: .private)") }
    }

    // MARK: Speaking

    func speak(_ text: String, then: (() -> Void)? = nil) {
        guard !isListening && !isStarting else { return }
        let clean = Self.plain(text)
        guard !clean.isEmpty else { then?(); return }
        stopSpeaking()
        do {
            if carAudio {
                try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [])
            } else {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            }
            try AVAudioSession.sharedInstance().setActive(true)
            sessionActive = true
        } catch {
            failListening("Couldn't start voice playback. Try again.")
            return
        }
        let u = AVSpeechUtterance(string: clean)
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        u.voice = AVSpeechSynthesisVoice(language: Locale.preferredLanguages.first)
        utterance = u
        onSpokenDone = then
        isSpeaking = true
        synth.speak(u)
    }

    /// CarPlay: release the audio session so the car's media resumes when the conversation ends.
    func releaseAudio() {
        stopSpeaking()
        cancelListening()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stopSpeaking() {
        utterance = nil
        onSpokenDone = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        isSpeaking = false
        if !isListening && !isStarting { deactivateAudio() }
    }

    /// Markdown → speakable text (drop code blocks, links' URLs, symbols).
    static func plain(_ md: String) -> String {
        var s = md.replacingOccurrences(of: #"```[\s\S]*?```"#, with: " (code omitted) ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[*_`#>|]"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Voice: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.utterance === utterance else { return }
            self.utterance = nil
            self.isSpeaking = false
            let next = self.onSpokenDone
            self.onSpokenDone = nil
            self.deactivateAudio()
            next?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.utterance === utterance else { return }
            self.stopSpeaking()
            self.conversationMode = false
        }
    }
}
