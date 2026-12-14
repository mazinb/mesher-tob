import Foundation
import AVFoundation
import Speech
import Observation

/// On-device voice: dictation into the composer, read-aloud for replies, and a
/// hands-free conversation mode (listen → send on a pause → speak the reply →
/// listen again). The gateway's own `voice.*` RPCs drive the *server's*
/// microphone and speakers, so the phone keeps audio local.
@MainActor
@Observable
final class Voice: NSObject {
    static let shared = Voice()

    var isListening = false
    var isSpeaking = false
    var transcript = ""
    var conversationMode = false
    var readAloud = false
    /// CarPlay: play-and-record, default mode, no mixing or ducking, released after each conversation.
    var carAudio = false
    var error: String?

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private let recognizer = SFSpeechRecognizer()
    @ObservationIgnored private let synth = AVSpeechSynthesizer()
    @ObservationIgnored private var silenceTimer: Timer?
    @ObservationIgnored private var onFinished: ((String) -> Void)?
    @ObservationIgnored private var onSpokenDone: (() -> Void)?

    override init() {
        super.init()
        synth.delegate = self
    }

    // MARK: Listening

    func requestPermissions() async -> Bool {
        let speech = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
        let mic = await AVAudioApplication.requestRecordPermission()
        if !(speech && mic) { error = "Allow Microphone and Speech Recognition for Hermes in Settings." }
        return speech && mic
    }

    /// Starts dictation. `partial` streams text; `finished` fires after a pause
    /// (auto-stop) or when `stopListening()` is called.
    func startListening(autoStopAfterPause: Bool, partial: @escaping (String) -> Void, finished: @escaping (String) -> Void) async {
        guard !isListening else { return }
        stopSpeaking()
        guard await requestPermissions() else { return }
        guard let recognizer, recognizer.isAvailable else { error = "Speech recognition isn't available right now."; return }

        do {
            let session = AVAudioSession.sharedInstance()
            if carAudio {
                try session.setCategory(.playAndRecord, mode: .default, options: [])
            } else {
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
            }
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
            request = req
            transcript = ""
            onFinished = finished

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak req] buffer, _ in
                req?.append(buffer)
            }
            engine.prepare()
            try engine.start()
            isListening = true
            Haptics.soft()

            task = recognizer.recognitionTask(with: req) { [weak self] result, err in
                Task { @MainActor in
                    guard let self else { return }
                    if let result {
                        self.transcript = result.bestTranscription.formattedString
                        partial(self.transcript)
                        if autoStopAfterPause { self.armSilenceTimer() }
                        if result.isFinal { self.finishListening() }
                    } else if err != nil {
                        self.finishListening()
                    }
                }
            }
        } catch {
            self.error = error.localizedDescription
            teardownAudio()
        }
    }

    func stopListening() { finishListening() }

    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishListening() }
        }
    }

    private func finishListening() {
        guard isListening else { return }
        silenceTimer?.invalidate()
        request?.endAudio()
        task?.cancel()
        teardownAudio()
        isListening = false
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let done = onFinished
        onFinished = nil
        done?(text)
    }

    private func teardownAudio() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request = nil
        task = nil
    }

    // MARK: Speaking

    func speak(_ text: String, then: (() -> Void)? = nil) {
        let clean = Self.plain(text)
        guard !clean.isEmpty else { then?(); return }
        stopSpeaking()
        if carAudio {
            try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [])
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        let u = AVSpeechUtterance(string: clean)
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        u.voice = AVSpeechSynthesisVoice(language: Locale.preferredLanguages.first)
        onSpokenDone = then
        isSpeaking = true
        synth.speak(u)
    }

    /// Gives the audio back to other apps (the car radio, music) once voice is no longer in use.
    func releaseAudio() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stopSpeaking() {
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        isSpeaking = false
        onSpokenDone = nil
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
            self.isSpeaking = false
            let next = self.onSpokenDone
            self.onSpokenDone = nil
            next?()
        }
    }
}
