import FluidAudio
import Foundation
import os

/// Kokoro, a natural-sounding voice that runs on this Mac. The model is downloaded once.
@MainActor
final class NaturalVoice {
    static let shared = NaturalVoice()
    private static let voice = "bm_george"
    private static let speed: Float = 1.05

    private let log = Logger(subsystem: "app.glide", category: "natural-voice")
    private let manager = KokoroAneManager(defaultVoice: NaturalVoice.voice, version: .v3)
    private var loading: Task<Void, Never>?
    private(set) var isReady = false

    func prepare() {
        guard !isReady, loading == nil else { return }
        let started = Date()
        loading = Task {
            do {
                try await manager.initialize(prewarm: .stages)
                _ = try await manager.synthesize(text: "Ready.", speed: Self.speed)
                isReady = true
                log.info("Ready in \(Date().timeIntervalSince(started), privacy: .public) s")
            } catch {
                log.error("Couldn't load: \(error.localizedDescription, privacy: .public)")
            }
            loading = nil
        }
    }

    func wav(for text: String) async throws -> Data {
        Self.louder(try await manager.synthesize(text: text, speed: Self.speed))
    }

    /// Kokoro speaks quietly (about -25 dB on average). Brings 16-bit WAV speech to about -15 dB, rounding
    /// off the peaks so they don't distort.
    static func louder(_ wav: Data) -> Data {
        guard let tag = wav.range(of: Data("data".utf8)), wav.count > tag.upperBound + 4 else { return wav }
        let start = tag.upperBound + 4
        let samples = wav[start...].withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32_768 }
        }
        // Loudness of the speech itself, without the pauses.
        let voiced = samples.filter { abs($0) > 0.01 }
        guard !voiced.isEmpty else { return wav }
        let rms = (voiced.reduce(0) { $0 + $1 * $1 } / Float(voiced.count)).squareRoot()
        let gain = min(6, max(1, 0.2 / rms))
        var result = Data(wav[..<start])
        result.reserveCapacity(wav.count)
        for sample in samples {
            let x = sample * gain
            let size = abs(x)
            let limited = size <= 0.6 ? size : 0.6 + 0.37 * tanh((size - 0.6) / 0.37)
            withUnsafeBytes(of: Int16((x < 0 ? -limited : limited) * 32_767).littleEndian) { result.append(contentsOf: $0) }
        }
        return result
    }

    /// What reads well aloud: no markdown, and one piece per sentence so the first starts sooner.
    static func sentences(_ text: String) -> [String] {
        let plain = text
            .replacingOccurrences(of: #"https?://\S+"#, with: "the link", options: .regularExpression)
            .replacingOccurrences(of: #"[*_`#>|]+"#, with: " ", options: .regularExpression)
        var result: [String] = []
        plain.enumerateSubstrings(in: plain.startIndex..., options: .bySentences) { sentence, _, _, _ in
            let trimmed = (sentence ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains(where: { $0.isLetter || $0.isNumber }) { result.append(trimmed) }
        }
        return result
    }

    /// `Glide --say "text" out.wav`: writes the spoken text to a file and prints how long it took.
    static func say(_ text: String, to path: String) async -> Int32 {
        shared.prepare()
        await shared.loading?.value
        guard shared.isReady else { print("voice not available"); return 1 }
        for (index, sentence) in sentences(text).enumerated() {
            let started = Date()
            guard let data = try? await shared.wav(for: sentence) else { print("failed: \(sentence)"); return 1 }
            print(String(format: "%.0f ms, %.1f s of audio: ", Date().timeIntervalSince(started) * 1000,
                         Double(data.count - 44) / 48_000), sentence)
            try? data.write(to: URL(fileURLWithPath: index == 0 ? path : path + ".\(index).wav"))
        }
        return 0
    }
}
