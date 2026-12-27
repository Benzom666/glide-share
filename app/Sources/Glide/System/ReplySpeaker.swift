import AVFoundation
import Combine
import os

/// Reads the agent's replies aloud when "Speak replies" is on.
///
/// Uses the best installed (non-novelty) voice for the voice locale, or the system language
/// when none is set. Honors the user's Spoken Content / VoiceOver voice and rate when an
/// assistive technology is active.
@MainActor
final class ReplySpeaker {
    private let settings: AppSettings
    private let synthesizer = AVSpeechSynthesizer()
    private let log = Logger(subsystem: "app.glide", category: "reply")
    private var cachedVoice: (language: String, voice: AVSpeechSynthesisVoice?)?
    private var subscriptions: Set<AnyCancellable> = []

    init(settings: AppSettings) {
        self.settings = settings

        // Turning the setting off silences a reply that is already playing.
        settings.$speakReplies
            .removeDuplicates()
            .sink { [weak self] enabled in
                if !enabled { self?.stop() }
            }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.cachedVoice = nil }
            .store(in: &subscriptions)
    }

    var isSpeaking: Bool { synthesizer.isSpeaking || playback != nil }

    private var queue: [String] = []
    /// When the current reply became audible.
    private(set) var audibleSince: Date?
    private var playback: Task<Void, Never>?
    private var player: AVAudioPlayer?

    /// Plays the queue sentence by sentence, preparing the next one while the current one plays.
    private func startPlayback() {
        guard playback == nil else { return }
        playback = Task { [weak self] in
            var next: Task<Data?, Never>?
            while let self, !Task.isCancelled {
                if next == nil {
                    guard !self.queue.isEmpty else { break }
                    next = Self.synthesis(of: self.queue.removeFirst())
                }
                let data = await next?.value
                next = nil
                guard !Task.isCancelled else { return }
                guard let data, let player = try? AVAudioPlayer(data: data) else { continue }
                self.player = player
                player.play()
                if self.audibleSince == nil {
                    self.audibleSince = Date()
                    self.log.info("Reply audible")
                }
                if !self.queue.isEmpty { next = Self.synthesis(of: self.queue.removeFirst()) }
                while player.isPlaying, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(30)) }
                guard !Task.isCancelled else { return }
            }
            self?.player = nil
            self?.playback = nil
            self?.audibleSince = nil
        }
    }

    private static func synthesis(of sentence: String) -> Task<Data?, Never> {
        Task { try? await NaturalVoice.shared.wav(for: sentence) }
    }

    /// Speaks `text`, cutting off anything still being spoken. Does nothing when replies are muted.
    func speak(_ text: String) {
        guard settings.speakReplies else { return }
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return }

        if settings.jarvisMode, NaturalVoice.shared.isReady {
            queue += NaturalVoice.sentences(spoken)
            startPlayback()
            return
        }

        stop()
        let utterance = AVSpeechUtterance(string: spoken)
        utterance.voice = settings.jarvisMode ? (Self.jarvisVoice() ?? voice(for: speechLanguage)) : voice(for: speechLanguage)
        if settings.jarvisMode { utterance.pitchMultiplier = 0.92 }
        // A touch quicker than the default: replies are short status lines.
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.1)
        utterance.prefersAssistiveTechnologySettings = true
        synthesizer.speak(utterance)
    }

    func stop() {
        queue = []
        audibleSince = nil
        playback?.cancel()
        playback = nil
        if let player {
            // A very short fade: cutting speech dead makes a click.
            player.setVolume(0, fadeDuration: 0.06)
            Task { try? await Task.sleep(for: .milliseconds(80)); player.stop() }
        }
        player = nil
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - Voice selection

    /// The best installed copy of the British male voice Daniel (Enhanced or Premium if downloaded).
    private static func jarvisVoice() -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == "en-GB" && $0.name.hasPrefix("Daniel") }
            .max { $0.quality.rawValue < $1.quality.rawValue }
    }

    /// BCP-47 language for speech: the voice locale setting, or the system language.
    private var speechLanguage: String {
        let identifier = settings.voiceLocale.trimmingCharacters(in: .whitespacesAndNewlines)
        return identifier.isEmpty
            ? AVSpeechSynthesisVoice.currentLanguageCode()
            : identifier.replacingOccurrences(of: "_", with: "-")
    }

    /// The highest-quality installed voice for `language` (exact match first, then the same
    /// base language), skipping novelty and personal voices. Cached per language.
    private func voice(for language: String) -> AVSpeechSynthesisVoice? {
        if let cachedVoice, cachedVoice.language == language { return cachedVoice.voice }

        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        let baseLanguage = Self.baseLanguage(of: language)
        let exact = voices.filter { $0.language.caseInsensitiveCompare(language) == .orderedSame }
        let candidates = exact.isEmpty ? voices.filter { Self.baseLanguage(of: $0.language) == baseLanguage } : exact
        let best = candidates.max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: language)

        cachedVoice = (language, best)
        return best
    }

    private static func baseLanguage(of identifier: String) -> String {
        (identifier.split(separator: "-").first.map(String.init) ?? identifier).lowercased()
    }
}
