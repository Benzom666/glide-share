import AppKit
import AVFoundation
import Combine
import GlideCore
import os

/// Keeps the microphone on and passes on only requests that say "Jarvis" (and, once the user's voice has
/// been learned, only the user's). Everything else is dropped on this Mac: no model sees it.
@MainActor
final class JarvisMode {
    private enum State {
        case waiting
        /// "Jarvis" was said alone: the next words until the date are the request.
        case called(until: Date)
        case learning(samples: [[Float]], until: Date)
    }

    private static let samplesNeeded = 4

    private let settings: AppSettings
    private let speech: SpeechListener
    private let speaker: ReplySpeaker
    private let say: (String) -> Void
    private let note: (String) -> Void
    private let setListening: (Bool) -> Void
    private let showError: (String) -> Void
    private let stopTask: () -> Void
    private let submit: (String) -> Void
    private let log = Logger(subsystem: "app.glide", category: "jarvis")

    private var state = State.waiting
    private var wantsListening = false

    /// The request sent last, so words that follow right after it can be added to it.
    private var lastRequest: (text: String, at: Date, additions: Int)?
    /// The words being heard now carry on the request just sent.
    private var isContinuing = false
    private var stoppedForContinuation = false
    private var hadWords = false
    /// These words arrived while a reply played on loudspeakers: probably the reply itself.
    private var overheardReply = false
    private var lastReply: (text: String, at: Date)?
    /// Requests don't need the name; `AddresseeCheck` judges what was meant for the assistant.
    private var isOpen: Bool { settings.openListening && AddresseeCheck.isAvailable }
    /// New words this soon after a request was sent belong to it.
    private static let continuationWindow: TimeInterval = 3
    private static let maxAdditions = 4
    private var watchdog: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var tail: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(settings: AppSettings, speech: SpeechListener, speaker: ReplySpeaker, say: @escaping (String) -> Void,
         note: @escaping (String) -> Void, setListening: @escaping (Bool) -> Void,
         showError: @escaping (String) -> Void, stopTask: @escaping () -> Void, submit: @escaping (String) -> Void) {
        self.settings = settings
        self.speech = speech
        self.speaker = speaker
        self.say = say
        self.note = note
        self.setListening = setListening
        self.showError = showError
        self.stopTask = stopTask
        self.submit = submit
    }

    /// Follows the setting: on starts listening right away, off goes back to the microphone button.
    func start() {
        settings.$jarvisMode.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] on in
            self?.modeChanged(on)
        }.store(in: &cancellables)
        // The microphone session doesn't survive sleep reliably: start a new one.
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.settings.jarvisMode, self.wantsListening else { return }
                self.speech.stop()
                self.listen(after: 2)
            }.store(in: &cancellables)
    }

    /// The microphone can go silent without an error (Bluetooth): start it again when nothing arrives.
    private func watchMicrophone() {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            var deafChecks = 0
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled else { return }
                tick += 1
                let silentFor = Date().timeIntervalSince(self.speech.lastTextAt)
                if tick % 4 == 0 {
                    self.log.info("Mic level \(self.speech.takePeakLevel(), privacy: .public), last words \(Int(silentFor), privacy: .public) s ago")
                }
                // Voices are audible but no words come: the recognizer is stuck. Start it again.
                deafChecks = self.speech.heardVoice(within: 2) && silentFor > 25 && !self.isAwaitingWords ? deafChecks + 1 : 0
                if deafChecks >= 3, self.wantsListening, self.speech.isListening {
                    self.log.error("Hearing sound but no words: restarting recognition")
                    self.speech.stop()
                    self.listen(after: 0.5)
                    return
                }
                guard self.wantsListening, self.speech.isListening,
                      Date().timeIntervalSince(self.speech.lastAudioAt) > 8 else { continue }
                self.log.error("No sound from the microphone: restarting it")
                self.speech.stop()
                self.listen(after: 0.5)
            }
        }
    }

    /// Saying the name over a reply silences it.
    private func interruptIfNeeded(_ text: String) {
        guard speaker.isSpeaking else { return }
        if WakeWord.hasName(text) { speaker.stop() }
    }

    /// It asked something: the answer doesn't need the name. Not on loudspeakers, where it would hear itself.
    func replied(_ text: String) {
        lastReply = (text, Date())
        if isOpen { return } // The answer is judged like everything else.
        guard settings.jarvisMode, HeadphoneOutput.isActive, case .waiting = state,
              text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") else { return }
        // Time to speak the question, then to answer it.
        state = .called(until: Date().addingTimeInterval(Double(text.count) / 14 + 12))
        log.info("Asked a question: waiting for the answer")
    }

    private func modeChanged(_ on: Bool) {
        state = .waiting
        if on {
            speech.shouldDeliver = { [weak self] in self?.isRelevant($0) ?? false }
            speech.onSpoken = { [weak self] in self?.heard($0, apple: $1, audio: $2) }
            speech.pauseAfter = { [weak self] text, normal in
                self.map { $0.isAddressed(text) || $0.isOpen } == true ? WakeWord.pause(after: text, normal: normal) : max(normal, 0.9)
            }
            // Longer requests wait for real quiet; noise can't hold back a short one for long.
            speech.holdAfter = { [weak self] text in
                guard self.map({ $0.isAddressed(text) || $0.isOpen }) == true else { return 0.3 }
                return text.split(separator: " ").count > 5 ? 2.0 : 0.6
            }
            VoiceID.shared.prepare()
            NaturalVoice.shared.prepare()
            if isOpen { AddresseeCheck.prepare() }
            wantsListening = true
            listen(after: 0)
        } else {
            speech.shouldDeliver = nil
            speech.onSpoken = nil
            speech.pauseAfter = nil
            speech.holdAfter = nil
            if wantsListening { mute() }
        }
    }

    /// The shortcut: same as saying the name, for when the room is loud. Pressing again sends what was
    /// said so far right away, or cancels when nothing was.
    func call() {
        let pending = speech.pendingText
        if speech.isListening, !pending.isEmpty, isAddressed(pending) {
            log.info("Sent by shortcut")
            speech.commitNow()
            return
        }
        speaker.stop()
        if case .called(let until) = state, until > Date() {
            state = .waiting
            note("Cancelled")
            return
        }
        if speech.isListening {
            speech.startOver()
        } else {
            wantsListening = true
            listen(after: 0)
        }
        state = .called(until: Date().addingTimeInterval(12))
        log.info("Called by shortcut")
        NSSound(named: "Pop")?.play()
    }

    func toggle() {
        if wantsListening { mute() } else { wantsListening = true; listen(after: 0) }
    }

    private func mute() {
        wantsListening = false
        retry?.cancel()
        state = .waiting
        speech.stop()
        setListening(false)
    }

    /// Listening stopped by itself. True when it will be started again.
    func recover() -> Bool {
        guard settings.jarvisMode, wantsListening else { return false }
        listen(after: 5)
        return true
    }

    private func listen(after seconds: Double) {
        retry?.cancel()
        retry = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            guard let self, !Task.isCancelled, self.wantsListening, !self.speech.isListening else { return }
            do {
                try await self.speech.start()
                self.watchMicrophone()
                self.setListening(self.speech.isListening)
                self.log.info("Listening for the name")
            } catch {
                guard !Task.isCancelled else { return }
                self.setListening(false)
                self.log.error("Couldn't listen: \(error.localizedDescription, privacy: .public)")
                if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                    self.listen(after: 10)
                } else {
                    self.wantsListening = false
                    self.showError(error.localizedDescription)
                }
            }
        }
    }

    // MARK: What was said

    /// A request is expected right now.
    var isAwaitingWords: Bool {
        switch state {
        case .waiting: return false
        case .called(let until), .learning(_, let until): return until > Date()
        }
    }

    private func isRelevant(_ text: String) -> Bool {
        if isAwaitingWords || isContinuing || WakeWord.mightContain(text) { return true }
        // A single word only means something as an answer or as "stop".
        return isOpen && (text.split(separator: " ").count >= 2 || WakeWord.isStop(text) || askedQuestion)
    }

    /// How long after the last request or reply the user is still taken to be in conversation.
    private static let conversationWindow: TimeInterval = 60

    /// The exchange going on right now; nil once it has been quiet for a while.
    private var recent: AddresseeCheck.Recent? {
        guard let lastRequest else { return nil }
        let reply = lastReply.flatMap { $0.at >= lastRequest.at ? $0 : nil }
        guard Date().timeIntervalSince(reply?.at ?? lastRequest.at) < Self.conversationWindow else { return nil }
        return AddresseeCheck.Recent(request: lastRequest.text, reply: reply?.text ?? "")
    }

    private var askedQuestion: Bool {
        recent?.reply.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") ?? false
    }

    /// On loudspeakers the microphone hears the reply too.
    private func isOwnReply(_ text: String) -> Bool {
        guard !HeadphoneOutput.isActive, let lastReply, Date().timeIntervalSince(lastReply.at) < 60 else { return false }
        let said = Set(TranscriptWords.split(lastReply.text)), heard = TranscriptWords.split(text)
        guard !heard.isEmpty else { return false }
        return Double(heard.filter(said.contains).count) / Double(heard.count) >= 0.7
    }

    private func isAddressed(_ text: String) -> Bool { isAwaitingWords || isContinuing || WakeWord.match(text) != nil }

    /// Other people's conversations don't show in the bar.
    func shouldShow(_ text: String) -> Bool {
        interruptIfNeeded(text)
        trackSpeaking(text)
        return isAddressed(text)
    }

    /// Follows the live words: keeps the window open while the user talks, and notices when they carry
    /// on after their request was already sent.
    private func trackSpeaking(_ text: String) {
        guard !text.isEmpty else { hadWords = false; return }
        if speaker.isSpeaking, !HeadphoneOutput.isActive { overheardReply = true }
        let isStart = !hadWords
        hadWords = true
        if isStart, isOpen { // Again even if loaded before: it may have gone cold.
            AddresseeCheck.discard()
            AddresseeCheck.prepare(inConversation: recent != nil)
        }
        if case .called(let until) = state, until > Date() {
            state = .called(until: max(until, Date().addingTimeInterval(8)))
            return
        }
        if isStart, case .waiting = state, let last = lastRequest, last.additions < Self.maxAdditions,
           Date().timeIntervalSince(last.at) < Self.continuationWindow,
           !speaker.isSpeaking || HeadphoneOutput.isActive { // On loudspeakers it may be hearing itself.
            isContinuing = true
        }
        // Really talking, not a cough: don't act or answer on half of it.
        if isContinuing, !stoppedForContinuation, WakeWord.match(text) == nil, text.split(separator: " ").count >= 3 {
            stoppedForContinuation = true
            log.info("Still talking: holding the task")
            speaker.stop()
            stopTask()
        }
    }

    private func heard(_ text: String, apple: String, audio: [Float]?) {
        let previous = tail
        let continuing = isContinuing
        let stopped = stoppedForContinuation
        isContinuing = false
        stoppedForContinuation = false
        let echo = overheardReply
        overheardReply = false
        tail = Task { [weak self] in
            await previous?.value
            await self?.handle(text, apple: apple, audio: audio, continuing: continuing, stopped: stopped, echo: echo)
        }
    }

    private func handle(_ text: String, apple: String, audio: [Float]?, continuing: Bool, stopped: Bool, echo: Bool) async {
        guard settings.jarvisMode else { return }
        if case .learning(let samples, let until) = state {
            if until > Date() { await learn(samples, audio: audio, until: until); return }
            state = .waiting
            say("I didn't hear enough to learn your voice. Say my name and learn my voice to try again.")
            return
        }

        var match = WakeWord.match(text) ?? WakeWord.match(apple)
        // "Jarvis" was just said in the user's voice: the request after it isn't checked again, since
        // a couple of words are too short to judge.
        var isFollowUp = false
        if case .called(let until) = state, until > Date() {
            isFollowUp = true
            if match == nil { match = .command(text) }
        }
        if match == nil, continuing, let last = lastRequest {
            if WakeWord.isStop(text) {
                match = .command(text)
            } else if isOpen, await !AddresseeCheck.isForAssistant(text, recent: .init(request: last.text, reply: "")) {
                log.info("Not part of the request: \(text.split(separator: " ").count, privacy: .public) words")
                if stopped { submit(last.text) } // It was held for nothing: carry on.
                return
            } else if stopped || text.split(separator: " ").count >= 2 {
                let whole = last.text + " " + text
                lastRequest = (whole, Date(), last.additions + 1)
                speaker.stop()
                log.info("Added \(text.split(separator: " ").count, privacy: .public) words to the request")
                submit(whole)
                return
            }
        }
        if match == nil, isOpen, !echo, !isOwnReply(text) {
            if WakeWord.isStop(text) {
                match = .command(text)
            } else {
                let started = Date()
                let context = recent
                let isForMe = await AddresseeCheck.isForAssistant(text, recent: context)
                log.info("Meant for me: \(isForMe, privacy: .public)\(context == nil ? "" : " (in conversation)", privacy: .public), \(text.split(separator: " ").count, privacy: .public) words, judged in \(Date().timeIntervalSince(started), format: .fixed(precision: 2), privacy: .public) s")
                if isForMe {
                    if AddresseeCheck.needsName(text) {
                        note("Say “Jarvis” first to delete or pay for something")
                    } else {
                        match = .command(text)
                    }
                }
            }
        }
        guard let match else {
            log.info("Ignored: not addressed by name")
            return
        }

        // Anyone may stop it; everything else needs the user's voice once it is known.
        if case .command(let command) = match, WakeWord.isStop(command) {
            state = .waiting
            lastRequest = nil
            speaker.stop()
            stopTask()
            return
        }
        if !isFollowUp, settings.onlyMyVoice, VoiceID.shared.isEnrolled, await !VoiceID.shared.isUser(audio) {
            note("Ignored: that didn't sound like you")
            return
        }
        switch match {
        case .called:
            state = .called(until: Date().addingTimeInterval(9))
            log.info("Called: waiting for the request")
            // A short sound, not words: people go straight on with the request.
            NSSound(named: "Pop")?.play()
        case .command(let command) where WakeWord.isLearnVoice(command):
            state = .learning(samples: [], until: Date().addingTimeInterval(120))
            say("Ready to learn your voice. Please say four sentences, about three seconds each, and pause after each one.")
        case .command(let command):
            state = .waiting
            speaker.stop()
            log.info("Request sent: \(command.split(separator: " ").count, privacy: .public) words")
            lastRequest = (command, Date(), 0)
            submit(command)
        }
    }

    private func learn(_ samples: [[Float]], audio: [Float]?, until: Date) async {
        // On loudspeakers its own voice must not end up in the voiceprint.
        if speaker.isSpeaking, !HeadphoneOutput.isActive { return }
        guard let audio, let sample = await VoiceID.shared.embed(audio, minimumSeconds: 1.2) else {
            note("A little longer, please")
            return
        }
        let all = samples + [sample]
        guard all.count >= Self.samplesNeeded else {
            state = .learning(samples: all, until: until)
            note("Learning your voice: \(all.count) of \(Self.samplesNeeded)")
            NSSound(named: "Tink")?.play()
            return
        }
        state = .waiting
        VoiceID.shared.save(all)
        say("Voice profile complete. From now on, I answer only to you.")
    }
}
