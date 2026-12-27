import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Decides whether something overheard was meant for the assistant or for someone else in the room.
/// Uses Apple's on-device language model, so nothing said nearby leaves this Mac to be judged.
/// Anything unclear, or a failure, counts as not meant for the assistant.
enum AddresseeCheck {
    /// What the assistant and the user last said to each other, if that was moments ago.
    struct Recent: Sendable { let request: String; let reply: String }

    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) { return SystemLanguageModel.default.isAvailable }
        #endif
        return false
    }

    /// Nothing was said to the assistant lately.
    private static let coldRules = """
        A voice assistant controls the user's Mac. Its microphone hears everything in the room: requests to the \
        assistant, the user chatting with friends or on the phone, and TV. Decide who one overheard sentence is \
        meant for. People talk casually, ramble and make speech-recognition errors.
        Answer "assistant" when the sentence asks for something done on a computer or online, or asks a question \
        an AI could answer: apps, websites, tabs, files, clicking, typing, searching, video, music, volume, \
        messages, notes, facts, help with work, what is on the screen. Casual phrasing counts: "I want you to", \
        "can you", "let's", "I need", "why is it not".
        Answer "other" for talk between people: someone's life, plans, feelings or day, gossip and stories, \
        reactions, TV dialogue, physical errands, and meaningless fragments.
        Examples:
        "open YouTube and search for lofi music" -> assistant
        "can you text Anna that I'm on my way" -> assistant
        "okay so I want you to go on Chrome and find me some cheap shoes" -> assistant
        "scroll up a little" -> assistant
        "turn the sound down" -> assistant
        "are you coming tonight" -> other
        "what are you up to this weekend" -> other
        "pass me the charger" -> other
        "yeah I told him that already" -> other
        """

    /// The user is in the middle of working with the assistant.
    private static let conversationRules = """
        A user is in the middle of a spoken conversation with a voice assistant that controls their Mac. You get \
        the last exchange and the next sentence heard. Most sentences now are for the assistant, but the user may \
        turn to a friend, take a call, or a TV may be on.
        Answer "assistant" for anything that could be said to the assistant: a request, question, answer, \
        correction, complaint, feedback or thanks about what it is doing, or a change of mind.
        Answer "other" only when it is clearly for another person or from a TV: someone's life, plans, food, \
        feelings or day, gossip and stories about people, greeting a friend, physical errands.
        Examples:
        "no not that one the other tab" -> assistant
        "why did you do that" -> assistant
        "yes go ahead" -> assistant
        "that's wrong try again" -> assistant
        "it's still not working" -> assistant
        "bro are you hungry" -> other
        "she told me she's not coming" -> other
        "can you pass me the water" -> other
        """

    /// The session loaded ahead for the next sentence (a `LanguageModelSession`).
    @MainActor private static var warm: Any?
    @MainActor private static var warmIsConversation = false

    /// Loads the model while someone is still talking: it goes cold between sentences, which costs over a second.
    @MainActor static func prepare(inConversation: Bool = false) {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), isAvailable, warm == nil {
            let session = LanguageModelSession(model: SystemLanguageModel(guardrails: .permissiveContentTransformations), instructions: inConversation ? conversationRules : coldRules)
            session.prewarm()
            warm = session
            warmIsConversation = inConversation
        }
        #endif
    }

    @MainActor static func discard() { warm = nil }

    @MainActor static func isForAssistant(_ text: String, recent: Recent? = nil) async -> Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26, *), isAvailable {
            let inConversation = recent != nil
            let ready = warmIsConversation == inConversation ? warm as? LanguageModelSession : nil
            let session = ready ?? LanguageModelSession(
                model: SystemLanguageModel(guardrails: .permissiveContentTransformations), instructions: inConversation ? conversationRules : coldRules)
            warm = nil // Each sentence is judged alone.
            var prompt = "\"\(text.prefix(600))\" ->"
            if let recent {
                prompt = """
                    User asked the assistant: "\(recent.request.suffix(200))"
                    Assistant said: "\(recent.reply.isEmpty ? "(working on it)" : String(recent.reply.prefix(200)))"
                    Next sentence: \(prompt)
                    """
            }
            let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 4)
            guard let answer = try? await session.respond(to: prompt, options: options).content else { return false }
            return answer.lowercased().contains("assistant")
        }
        #endif
        return false
    }

    /// Things that can't be undone need the name, so a friend's remark or the TV can't trigger them.
    static func needsName(_ text: String) -> Bool {
        let words = Set(text.lowercased().split { !$0.isLetter }.map(String.init))
        return !words.isDisjoint(with: ["delete", "erase", "buy", "purchase", "pay", "transfer", "checkout", "uninstall", "wipe"])
    }
}
