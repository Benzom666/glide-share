import Foundation

/// Finds "Jarvis" in what was said, so everything else can be ignored. Pure text logic.
public enum WakeWord {
    public enum Match: Equatable, Sendable {
        /// The name alone ("Hey Jarvis"): the request comes next.
        case called
        /// The name with a request ("Jarvis, open Safari").
        case command(String)
    }

    private static let names: Set<String> = ["jarvis", "jervis", "jarvus", "jarvas", "jarves"]
    /// What a recognizer may write for the name; worth a second look by the better model.
    private static let soundalikes: Set<String> = ["travis", "davis", "jarvi", "jar", "service", "harvest", "charvis"]
    private static let greetings: Set<String> = ["hey", "hi", "hello", "ok", "okay", "yo", "please", "and", "so", "um", "uh"]

    /// The name, or what a recognizer makes of it ("Javis", "Charvis", "Travis").
    static func isName(_ word: String) -> Bool {
        if names.contains(word) || ["travis", "darius", "jarius", "darvis", "jairus"].contains(word) { return true }
        guard (5...8).contains(word.count), let first = word.first, "jgc".contains(first),
              !["jars", "java", "jarvi", "canvas", "carves", "curves", "carvings", "carving"].contains(word) else { return false }
        return distance(word, "jarvis") <= (first == "j" ? 2 : 1)
            || (word.hasPrefix("ch") && distance(String(word.dropFirst()), "harvis") <= 1)
    }

    /// Levenshtein distance.
    private static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 1...max(a.count, 1) where i <= a.count {
            var previous = row[0]
            row[0] = i
            for j in 1...b.count {
                let current = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (a[i - 1] == b[j - 1] ? 0 : 1))
                previous = current
            }
        }
        return row[b.count]
    }

    private struct Word { let text: String; let range: Range<String.Index> }

    private static func words(in text: String) -> [Word] {
        var result: [Word] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { sub, range, _, _ in
            var word = (sub ?? "").lowercased()
            for suffix in ["'s", "’s"] where word.hasSuffix(suffix) { word.removeLast(suffix.count) }
            result.append(Word(text: word, range: range))
        }
        return result
    }

    private static let requestStarts: Set<String> = [
        "open", "close", "play", "pause", "search", "find", "go", "click", "type", "write", "show", "scroll", "stop",
        "cancel", "quit", "launch", "what's", "turn", "create", "take", "copy", "paste", "press", "select",
    ]

    /// The name anywhere at all.
    public static func hasName(_ text: String) -> Bool { words(in: text).contains { isName($0.text) } }

    public static func mightContain(_ text: String) -> Bool {
        words(in: text).contains { isName($0.text) || soundalikes.contains($0.text) }
    }

    /// The name counts when it addresses someone: at the start, after a greeting or punctuation, or as
    /// the last word. "I told Jarvis about it" does not. The last such mention wins.
    public static func match(_ text: String) -> Match? {
        let all = words(in: text)
        for index in all.indices.reversed() where isName(all[index].text) {
            let after = clean(String(text[all[index].range.upperBound...]))
            let gap = index == 0 ? "" : String(text[all[index - 1].range.upperBound..<all[index].range.lowerBound])
            let addressed = index == 0 || greetings.contains(all[index - 1].text)
                || gap.contains { ".,!?;:\n…".contains($0) }
            // In the middle of other talk: "… Jarvis open Safari".
            let next = index + 1 < all.count ? all[index + 1].text : ""
            if !addressed, requestStarts.contains(next) { return .command(after) }
            if addressed, !after.isEmpty { return .command(after) }
            if after.isEmpty {
                // Name last: the request is the sentence before it, if there is one.
                let before = String(text[..<all[index].range.lowerBound])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " ,;:.!?\n"))
                let sentence = before.split(whereSeparator: { ".!?\n".contains($0) }).last.map(String.init) ?? ""
                let meaningful = words(in: sentence).contains { !greetings.contains($0.text) }
                return meaningful ? .command(clean(sentence)) : .called
            }
        }
        return nil
    }

    private static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " ,;:.!?-–—\n…"))
    }

    /// Words a request doesn't end with: the speaker is still thinking.
    private static let unfinished: Set<String> = [
        "open", "close", "search", "find", "go", "click", "type", "write", "send", "play", "show", "tell", "make",
        "create", "put", "add", "move", "turn", "set", "look", "check", "the", "a", "an", "my", "your", "this's",
        "to", "for", "of", "in", "on", "at", "with", "from", "about", "and", "or", "then", "but", "so", "because",
        "can", "you", "could", "would", "please", "i", "want", "need", "is", "are", "what", "how", "um", "uh", "called",
        "if", "when", "while", "which", "also", "like", "after", "before", "by", "its", "their", "some", "as", "into",
        "maybe", "should", "will", "was", "were", "using", "sure", "next", "first", "hmm",
    ]

    /// How long a silence ends what was said: longer while it sounds unfinished, so a pause for thought
    /// doesn't send half a request.
    public static func pause(after text: String, normal: Double) -> Double {
        let request: String
        switch match(text) {
        case .called: return max(normal, 1.3) // "Jarvis…": the request usually follows.
        case .command(let command): request = command
        case nil: request = text
        }
        if isStop(request) { return min(normal, 0.5) }
        let all = words(in: request)
        if let last = all.last, unfinished.contains(last.text) { return max(normal, 3.0) }
        // Someone explaining something long stops to think and breathe; short commands stay quick.
        return all.count <= 5 ? max(normal, 1.2) : max(normal, 2.2)
    }

    public static func isStop(_ command: String) -> Bool {
        ["stop", "stop it", "stop that", "cancel", "cancel that", "never mind", "nevermind", "quiet", "be quiet", "enough"]
            .contains(clean(command).lowercased())
    }

    public static func isLearnVoice(_ command: String) -> Bool {
        let text = command.lowercased()
        return ["learn my voice", "remember my voice", "relearn my voice", "train my voice"].contains { text.contains($0) }
    }
}
