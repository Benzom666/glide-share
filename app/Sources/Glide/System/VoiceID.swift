import FluidAudio
import Foundation
import os

/// Tells the user's voice from other people's, on this Mac: compares a voiceprint (CAM++ embedding) of
/// each request with the one learned from the user. Only the voiceprint is stored, never audio.
@MainActor
final class VoiceID {
    static let shared = VoiceID()
    /// Cosine similarity needed to count as the same person.
    /// Short commands score lower than long sentences, so this is set low.
    static let threshold: Float = 0.40
    static let sampleRate = 16_000

    private static let key = "voiceprint"
    private let log = Logger(subsystem: "app.glide", category: "voice-id")
    private var loading: Task<CampPlusEmbedder, Error>?

    var voiceprint: [Float]? {
        (UserDefaults.standard.array(forKey: Self.key) as? [NSNumber])?.map(\.floatValue)
    }
    var isEnrolled: Bool { voiceprint?.count == CampPlusEmbedder.embeddingDim }

    func forget() { UserDefaults.standard.removeObject(forKey: Self.key) }

    func save(_ samples: [[Float]]) {
        guard let mean = Self.mean(samples) else { return }
        UserDefaults.standard.set(mean.map { NSNumber(value: $0) }, forKey: Self.key)
        log.info("Voiceprint saved from \(samples.count, privacy: .public) samples")
    }

    func prepare() { _ = loader() }

    private func loader() -> Task<CampPlusEmbedder, Error> {
        if let loading { return loading }
        let task = Task { try await CampPlusEmbedder.load() }
        loading = task
        return task
    }

    /// The voiceprint of a clip, or nil when it holds too little speech or the model isn't available.
    func embed(_ audio: [Float], minimumSeconds: Double) async -> [Float]? {
        var speech = Self.speechOnly(audio)
        guard Double(speech.count) >= minimumSeconds * Double(Self.sampleRate) else { return nil }
        // Very short clips give unstable voiceprints: repeat them up to 3 seconds.
        let clip = speech
        while speech.count < 3 * Self.sampleRate { speech += clip }
        do {
            return try await loader().value.embed(audio: Array(speech.suffix(12 * Self.sampleRate)))
        } catch {
            loading = nil // Try again next time (e.g. the download failed offline).
            log.error("Voiceprint failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Whether the enrolled user is speaking. Anything that can't be checked counts as someone else.
    func isUser(_ audio: [Float]?) async -> Bool {
        guard let voiceprint, let audio, let candidate = await embed(audio, minimumSeconds: 0.4) else { return false }
        let score = CampPlusEmbedder.cosine(voiceprint, candidate)
        log.info("Voice match \(score, privacy: .public)")
        return score >= Self.threshold
    }

    static func mean(_ samples: [[Float]]) -> [Float]? {
        guard var sum = samples.first else { return nil }
        for sample in samples.dropFirst() { for i in sum.indices { sum[i] += sample[i] } }
        let norm = max(sum.reduce(0) { $0 + $1 * $1 }.squareRoot(), 1e-9)
        return sum.map { $0 / norm }
    }

    /// Drops the quiet parts, judged against the loudest part of the clip.
    static func speechOnly(_ audio: [Float]) -> [Float] {
        let size = sampleRate / 33
        let frames = stride(from: 0, to: audio.count - size, by: size).map { audio[$0..<$0 + size] }
        let levels = frames.map { ($0.reduce(0) { $0 + $1 * $1 } / Float(size)).squareRoot() }
        guard let peak = levels.max(), peak > 0.001 else { return [] }
        return zip(frames, levels).filter { $0.1 > peak * 0.08 }.flatMap { Array($0.0) }
    }

    /// `Glide --voice-id a.wav b.wav …`: prints how alike each file's voice is to the first one's.
    static func compare(files: [String]) async -> Int32 {
        var first: [Float]?
        for file in files {
            guard let audio = try? AudioConverter(sampleRate: Double(sampleRate)).resampleAudioFile(URL(fileURLWithPath: file)),
                  let print1 = await shared.embed(audio, minimumSeconds: 0.4) else { print("\(file): failed"); return 1 }
            if first == nil { first = print1 }
            print(String(format: "%.3f", CampPlusEmbedder.cosine(first!, print1)), (file as NSString).lastPathComponent)
        }
        return 0
    }
}
