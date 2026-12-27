import AVFoundation
import Foundation
import GlideCore
import os
import Speech

/// Errors thrown by `SpeechListener.start()`.
enum SpeechListenerError: LocalizedError {
    case speechRecognitionDenied
    case speechRecognitionRestricted
    case microphoneDenied
    case microphoneRestricted
    case recognizerUnavailable(language: String)
    case speechModelUnavailable(language: String, detail: String)
    case noInputDevice
    case audioEngineFailed(String)

    var errorDescription: String? {
        switch self {
        case .speechRecognitionDenied:
            return "Glide isn't allowed to use Speech Recognition. Turn it on in System Settings > Privacy & Security > Speech Recognition."
        case .speechRecognitionRestricted:
            return "Speech recognition is restricted on this Mac (for example by Screen Time or a configuration profile)."
        case .microphoneDenied:
            return "Glide isn't allowed to use the microphone. Turn it on in System Settings > Privacy & Security > Microphone."
        case .microphoneRestricted:
            return "Microphone access is restricted on this Mac (for example by Screen Time or a configuration profile)."
        case .recognizerUnavailable(let language):
            return "Speech recognition for \(language) isn't available right now. Check your internet connection, or download the language under System Settings > Keyboard > Dictation."
        case .speechModelUnavailable(let language, let detail):
            return "Couldn't download Apple's speech model for \(language) (\(detail)). Check your internet connection and try again."
        case .noInputDevice:
            return "No microphone was found. Connect one or choose an input device in System Settings > Sound."
        case .audioEngineFailed(let detail):
            return "Couldn't start the microphone: \(detail)"
        }
    }
}

/// A source of live words for the current utterance. All calls and callbacks are on the main actor.
@MainActor
protocol LiveSpeechEngine: AnyObject {
    /// The current utterance's text so far (replaces the previous value).
    var onText: ((String) -> Void)? { get set }
    /// Recognition can't continue; listening stops with this message.
    var onFailure: ((String) -> Void)? { get set }
    /// Starts taking audio from `sink`. Called again with a new sink after the audio engine restarts.
    func attach(_ sink: SpeechAudioSink)
    /// The words so far were sent: start the next utterance with no text.
    func startNextUtterance()
    func end()
}

/// Live dictation that commits on short pauses.
///
/// One `AVAudioEngine` input tap runs for the whole listening session. Its audio feeds the live
/// recognizer (Apple's SpeechAnalyzer on macOS 26 and later, `SFSpeechRecognizer` before that or when
/// SpeechAnalyzer has no model for the language), whose words are reported through `onPartial` as they
/// arrive. Once no new words have arrived for `AppSettings.voiceCommitPause` seconds, the utterance is
/// committed and the recognizer starts on the next one immediately, so the user can keep talking while
/// Glide already works on the first part.
///
/// With "Best" voice accuracy the tap also keeps the last 35 s of audio; a committed utterance's audio
/// is transcribed again by Cohere Transcribe 2.0 Nano on this Mac (`VoiceModelStore`) and that text goes
/// to `onUtterance`, unless the model isn't ready, takes longer than
/// `FinalTranscriptDecision.deadline`, or returns something implausible: then Apple's text does.
/// Utterances are delivered in the order they were spoken. Audio route changes restart the engine.
/// All callbacks run on the main actor.
@MainActor
final class SpeechListener: SpeechListening {

    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    /// Replaces `onUtterance` when set: the final text, Apple's live text and the audio it came from.
    var onSpoken: ((_ text: String, _ appleText: String, _ audio: [Float]?) -> Void)?
    /// Utterances whose live text this refuses are dropped before any further work.
    var shouldDeliver: ((String) -> Bool)?
    /// How long a silence ends this utterance, given the usual pause.
    var pauseAfter: ((String, TimeInterval) -> TimeInterval)?
    /// How long audible speech may hold back an utterance whose words have stopped arriving.
    var holdAfter: ((String) -> TimeInterval)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var isListening = false
    /// When the microphone last delivered sound data (silence included).
    private(set) var lastAudioAt = Date()
    /// When the recognizer last produced new words.
    private(set) var lastTextAt = Date()
    /// Loudest level since last asked (0...1), for the log.
    private var peakLevel: Float = 0
    func takePeakLevel() -> Float { defer { peakLevel = 0 }; return peakLevel }
    func heardVoice(within seconds: TimeInterval) -> Bool { audioSink?.heardVoice(within: seconds) ?? false }

    func recentAudio(seconds: Double) -> [Float]? { recorder?.recent(seconds: seconds) }

    private enum Tuning {
        static let engineRestartAttempts = 15
        static let engineRestartDelay: Duration = .milliseconds(300)
        /// Lower bound for the commit pause, whatever the setting says.
        static let minimumCommitPause: TimeInterval = 0.25
        /// Speech energy this recent means the user is mid-word and the recognizer hasn't caught up.
        static let voiceHoldWindow: TimeInterval = 0.25
        /// Longest a commit is held for audible speech, so steady background noise can't block it.
        static let maxCommitHold: TimeInterval = 1.2
    }

    private let settings: AppSettings
    private let voiceModel: VoiceModelStore
    private let log = Logger(subsystem: "app.glide", category: "speech")
    /// Replaced on every start: a reused engine keeps the previous device's format, which fails
    /// when the input changes (e.g. from the 44.1 kHz built-in mic to 24 kHz AirPods).
    private var engine = AVAudioEngine()

    private var builtInMicrophone: BuiltInMicrophone?
    private var fileMicrophone: FileMicrophone?
    private var recognizer: LiveSpeechEngine?
    private var audioSink: SpeechAudioSink?
    /// Records audio for the on-device model; nil when Apple's text is used anyway.
    private var recorder: UtteranceRecorder?
    /// The on-device model's language for this session (nil: Apple's text).
    private var modelLanguage: String?
    nonisolated(unsafe) private var configurationObserver: NSObjectProtocol?

    /// Bumped by `start()` and `stop()` so an earlier `start()` still awaiting authorization gives up.
    private var startToken = 0

    /// The current utterance's text from the live recognizer.
    private var uncommittedText = ""
    private var lastDeliveredPartial = ""
    /// `uncommittedText` reduced to letters and digits; only changes here count as new speech.
    private var lastNormalizedText = ""

    /// The newest committed utterance still waiting for the on-device model; later ones wait for it.
    private var deliveryTail: Task<Void, Never>?

    private var commitTimer: Task<Void, Never>?
    private var engineRestartTimer: Task<Void, Never>?

    init(settings: AppSettings, voiceModel: VoiceModelStore) {
        self.settings = settings
        self.voiceModel = voiceModel
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    // MARK: - SpeechListening

    /// Asks for Speech Recognition and Microphone access if the user hasn't decided yet, then
    /// starts listening. Throws `SpeechListenerError` if access is denied or no recognizer or
    /// microphone is available. Returns without listening if `stop()` (or another `start()`)
    /// was called while waiting for the user to answer a permission prompt.
    func start() async throws {
        guard !isListening else { return }
        startToken &+= 1
        let token = startToken

        switch await SystemAuthorization.requestSpeechRecognition() {
        case .authorized: break
        case .restricted: throw SpeechListenerError.speechRecognitionRestricted
        default: throw SpeechListenerError.speechRecognitionDenied
        }
        switch await SystemAuthorization.requestMicrophone() {
        case .authorized: break
        case .restricted: throw SpeechListenerError.microphoneRestricted
        default: throw SpeechListenerError.microphoneDenied
        }
        guard token == startToken, !isListening, !Task.isCancelled else { return }

        let modelLanguage = settings.voiceModelLanguage
        // Download, compile and warm the model in the background; until it's ready Apple's text is sent.
        if modelLanguage != nil { voiceModel.prepare() }

        let recognizer = try await makeRecognizer(locale: settings.speechLocale)
        guard token == startToken, !isListening, !Task.isCancelled else {
            recognizer.end()
            return
        }
        let recorder = modelLanguage == nil && onSpoken == nil ? nil : UtteranceRecorder()
        self.recorder = recorder
        self.modelLanguage = modelLanguage
        do {
            try startAudioEngine()
        } catch {
            recognizer.end()
            self.recorder = nil
            throw error
        }
        recorder?.restart()

        self.recognizer = recognizer
        isListening = true
        lastTextAt = Date()
        lastAudioAt = Date()
        connect(recognizer)
    }

    func stop() {
        startToken &+= 1
        guard isListening else { return }
        isListening = false

        for timer in [commitTimer, engineRestartTimer] { timer?.cancel() }
        commitTimer = nil
        engineRestartTimer = nil

        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil

        if let fileMicrophone {
            fileMicrophone.stop()
            self.fileMicrophone = nil
        } else if let builtInMicrophone {
            builtInMicrophone.stop()
            self.builtInMicrophone = nil
        } else {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        recognizer?.end()
        recognizer = nil
        audioSink?.setConsumer(nil)
        audioSink = nil
        recorder = nil

        let hadPartial = !lastDeliveredPartial.isEmpty
        resetTranscript()
        if hadPartial { onPartial?("") }
        onLevel?(0)
    }

    /// Stops listening, first sending whatever was heard but not yet committed. Use this when
    /// the user turns the microphone off, so words spoken just before aren't lost.
    func stopAndCommit() {
        let pending = isListening ? uncommittedText : ""
        let audio = isListening && !pending.isEmpty ? recorder?.takeUtterance() : nil
        let language = modelLanguage
        stop()
        if !pending.isEmpty { deliver(appleText: pending, audio: audio, language: language) }
    }

    /// The words of the current utterance so far.
    var pendingText: String { uncommittedText }

    /// Sends the current utterance without waiting for a pause.
    func commitNow() {
        commitTimer?.cancel()
        commitUncommittedText()
    }

    /// Forgets the words heard so far, so what is said next stands alone.
    func startOver() {
        guard isListening else { return }
        _ = recorder?.takeUtterance()
        resetTranscript()
        recognizer?.startNextUtterance()
    }

    // MARK: - Setup

    /// SpeechAnalyzer when it can serve the language now (macOS 26+), else `SFSpeechRecognizer`. If
    /// SpeechAnalyzer's model for the language is missing it downloads in the background for next time;
    /// only when no `SFSpeechRecognizer` is available either does listening wait for that download.
    private func makeRecognizer(locale: Locale) async throws -> LiveSpeechEngine {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            do {
                if let analyzer = try await AnalyzerSpeechEngine.make(locale: locale, waitForModel: false) {
                    return analyzer
                }
            } catch {
                log.error("SpeechAnalyzer unavailable, using SFSpeechRecognizer: \(error.localizedDescription, privacy: .public)")
            }
        }
        #endif
        do {
            return LegacySpeechEngine(recognizer: try LegacySpeechEngine.makeRecognizer(locale: locale))
        } catch {
            #if compiler(>=6.2)
            if #available(macOS 26, *),
               let analyzer = try await AnalyzerSpeechEngine.make(locale: locale, waitForModel: true) {
                return analyzer
            }
            #endif
            throw error
        }
    }

    private func connect(_ recognizer: LiveSpeechEngine) {
        recognizer.onText = { [weak self] text in self?.recognized(text) }
        recognizer.onFailure = { [weak self] message in self?.recognizerFailed(message) }
        if let audioSink { recognizer.attach(audioSink) }
    }

    /// SpeechAnalyzer stopped: carry on with `SFSpeechRecognizer` (keeping the words heard so far) if
    /// there is one, else stop listening.
    private func recognizerFailed(_ message: String) {
        guard isListening else { return }
        log.error("Live recognition failed: \(message, privacy: .public)")
        guard !(recognizer is LegacySpeechEngine),
              let fallback = try? LegacySpeechEngine.makeRecognizer(locale: settings.speechLocale) else {
            fail(with: message)
            return
        }
        recognizer?.end()
        let replacement = LegacySpeechEngine(recognizer: fallback, carriedText: uncommittedText)
        recognizer = replacement
        connect(replacement)
    }

    /// Installs the input tap (with a fresh sink) and starts the engine.
    private func startAudioEngine() throws {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        builtInMicrophone?.stop()
        builtInMicrophone = nil
        fileMicrophone?.stop()
        fileMicrophone = nil
        if let path = DebugOptions.value(after: "--mic-file", in: CommandLine.arguments) {
            let sink = SpeechAudioSink(recorder: recorder, levelHandler: Self.levelHandler(for: self))
            guard let microphone = FileMicrophone(path: path, onBuffer: { sink.consume($0) }) else {
                throw SpeechListenerError.audioEngineFailed("can't read \(path)")
            }
            microphone.start()
            fileMicrophone = microphone
            audioSink = sink
            log.info("Microphone: file")
            return
        }
        if settings.useMacMicrophone {
            let sink = SpeechAudioSink(recorder: recorder, levelHandler: Self.levelHandler(for: self))
            if let microphone = BuiltInMicrophone(onBuffer: { sink.consume($0) }) {
                microphone.start()
                builtInMicrophone = microphone
                audioSink = sink
                log.info("Microphone: built-in")
                return
            }
            log.error("Built-in microphone unavailable: using the system's")
        }
        engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        log.info("Microphone: system default, \(format.sampleRate, privacy: .public) Hz")
        guard format.channelCount > 0, format.sampleRate > 0 else { throw SpeechListenerError.noInputDevice }

        let sink = SpeechAudioSink(recorder: recorder, levelHandler: Self.levelHandler(for: self))
        input.removeTap(onBus: 0)
        // nil format: tap in the bus's current format, which avoids a format-mismatch exception
        // if the device changes between reading the format and installing the tap.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: Self.tapBlock(feeding: sink))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw SpeechListenerError.audioEngineFailed(error.localizedDescription)
        }
        audioSink = sink
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleEngineRestart(attempt: 1) }
        }
    }

    /// Restarts after a short delay, so a burst of changes (Bluetooth switching to its microphone
    /// profile) causes one restart.
    private func scheduleEngineRestart(attempt: Int) {
        engineRestartTimer?.cancel()
        engineRestartTimer = Task { [weak self] in
            try? await Task.sleep(for: Tuning.engineRestartDelay)
            guard !Task.isCancelled else { return }
            self?.restartAudioEngine(attempt: attempt)
        }
    }

    /// Handles `AVAudioEngineConfigurationChange` (input device or sample rate changed): the
    /// engine has stopped itself, so reinstall the tap for the new format and start again.
    private func restartAudioEngine(attempt: Int) {
        engineRestartTimer?.cancel()
        engineRestartTimer = nil
        guard isListening else { return }

        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        audioSink?.setConsumer(nil)
        audioSink = nil
        do {
            try startAudioEngine()
            if let audioSink { recognizer?.attach(audioSink) }
        } catch {
            guard attempt < Tuning.engineRestartAttempts else {
                fail(with: Self.message(for: error))
                return
            }
            // Right after a route change the new device can briefly report no format; retry shortly.
            scheduleEngineRestart(attempt: attempt + 1)
        }
    }

    // MARK: - Live words

    private func recognized(_ text: String) {
        guard isListening else { return }
        let full = text.trimmingCharacters(in: .whitespacesAndNewlines)
        uncommittedText = full
        if full != lastDeliveredPartial {
            lastDeliveredPartial = full
            lastTextAt = Date()
            onPartial?(full)
        }
        // Punctuation and capitalization that the recognizer adds after the fact are not new
        // speech and must not push the commit back.
        let normalized = full.lowercased().filter { $0.isLetter || $0.isNumber }
        guard normalized != lastNormalizedText else { return }
        lastNormalizedText = normalized
        if normalized.isEmpty {
            commitTimer?.cancel()
            commitTimer = nil
        } else {
            scheduleCommit()
        }
    }

    // MARK: - Commit

    private func scheduleCommit() {
        commitTimer?.cancel()
        let usual = max(Tuning.minimumCommitPause, settings.voiceCommitPause)
        let pause = pauseAfter?(uncommittedText, usual) ?? usual
        commitTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(pause))
            // Live results lag the audio. If the microphone still hears speech, the user has
            // started the next words and committing now would cut them; wait for their words
            // (which reschedule this timer) or for real quiet.
            let hold = self.flatMap { $0.holdAfter?($0.uncommittedText) } ?? Tuning.maxCommitHold
            let holdUntil = ProcessInfo.processInfo.systemUptime + hold
            while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < holdUntil, self?.isHearingSpeech == true {
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard !Task.isCancelled else { return }
            self?.commitUncommittedText()
        }
    }

    private var isHearingSpeech: Bool {
        audioSink?.heardVoice(within: Tuning.voiceHoldWindow) ?? false
    }

    /// The user paused: send what they said and start listening for the next part right away.
    private func commitUncommittedText() {
        commitTimer = nil
        guard isListening else { return }
        let text = uncommittedText
        guard !text.isEmpty else { return }
        let audio = recorder?.takeUtterance()
        resetTranscript()
        recognizer?.startNextUtterance()
        deliver(appleText: text, audio: audio, language: modelLanguage)
    }

    /// Sends a committed utterance: with Apple's text at once, or after asking the on-device model
    /// (at most `FinalTranscriptDecision.deadline`). Keeps the order utterances were spoken in.
    private func deliver(appleText: String, audio: [Float]?, language: String?) {
        if let shouldDeliver, !shouldDeliver(appleText) {
            // One or two words may be the name misheard: note them to improve the matching. Longer speech isn't logged.
            let words = appleText.split(separator: " ").count
            log.info("Dropped \(words, privacy: .public) words without the name \(words <= 2 ? appleText : "", privacy: .public)")
            onPartial?("")
            return
        }
        // For recognizing the voice, recent audio will do when the utterance's own is too long to keep.
        let voiceAudio = onSpoken == nil ? nil : (audio ?? recorder?.recent(seconds: 8))
        guard let language else {
            if deliveryTail == nil {
                emitUtterance(appleText, appleText, voiceAudio) // Nothing pending: send synchronously, as before.
            } else {
                enqueueDelivery(appleText, voiceAudio) { appleText }
            }
            return
        }
        let seconds = Double(audio?.count ?? 0) / Double(UtteranceRecorder.sampleRate)
        let voiceModel = self.voiceModel
        let log = self.log
        enqueueDelivery(appleText, voiceAudio) {
            let outcome: ModelTranscriptOutcome
            if let audio {
                outcome = await voiceModel.transcribe(audio, language: language)
            } else {
                outcome = .audioUnavailable
            }
            let choice = FinalTranscriptDecision.choose(apple: appleText, model: outcome, audioSeconds: seconds)
            if let reason = choice.fallbackReason {
                log.info("Voice: sent Apple's text (\(reason, privacy: .public))")
            }
            return choice.text
        }
    }

    /// Works out an utterance's text (which may wait for the model) and sends it after every earlier one.
    private func enqueueDelivery(_ appleText: String, _ audio: [Float]?, _ text: @escaping @MainActor () async -> String) {
        let previous = deliveryTail
        let task = Task { @MainActor [weak self] in
            let final = await text()
            await previous?.value
            self?.emitUtterance(final, appleText, audio)
        }
        deliveryTail = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.deliveryTail == task { self?.deliveryTail = nil }
        }
    }

    private func emitUtterance(_ text: String, _ appleText: String, _ audio: [Float]?) {
        guard !text.isEmpty else { return }
        if let onSpoken { onSpoken(text, appleText, audio) } else { onUtterance?(text) }
        // The panel clears the live words when an utterance arrives: show what's been said since.
        onPartial?(isListening ? lastDeliveredPartial : "")
    }

    private func resetTranscript() {
        commitTimer?.cancel()
        commitTimer = nil
        uncommittedText = ""
        lastDeliveredPartial = ""
        lastNormalizedText = ""
    }

    private func fail(with message: String) {
        stop()
        onError?(message)
    }

    private func deliverLevel(_ level: Float) {
        guard isListening else { return }
        lastAudioAt = Date()
        peakLevel = max(peakLevel, level)
        onLevel?(level)
    }

    private static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Callback factories
    //
    // Built in nonisolated contexts so the closures don't inherit main-actor isolation: the tap
    // runs on an audio thread.

    nonisolated private static func tapBlock(feeding sink: SpeechAudioSink) -> AVAudioNodeTapBlock {
        { buffer, _ in sink.consume(buffer) }
    }

    nonisolated private static func levelHandler(for listener: SpeechListener) -> @Sendable (Float) -> Void {
        { [weak listener] level in
            // SpeechAudioSink always calls this on the main queue.
            MainActor.assumeIsolated { listener?.deliverLevel(level) }
        }
    }
}
