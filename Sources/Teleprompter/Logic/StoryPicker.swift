import Foundation
import FoundationModels

/// What the on-device model returns for one question.
@Generable
struct StoryChoice {
    // Declared first so it is generated first: naming what the question tests
    // before choosing gives the small model a reasoning step, and the competency
    // is also matched against the script's theme headings.
    @Guide(description: "In a few words, the skill or experience the question is really testing, e.g. 'handling failure', 'influencing without authority'.")
    var competency: String

    @Guide(description: "Letter codes of up to three stories that best demonstrate that competency, best first. Empty if none fits.", .maximumCount(3))
    var storyCodes: [String]
}

/// Asks Apple's on-device language model which prepared story answers a
/// question.
///
/// Keyword matching cannot connect meaning across different words: a failure
/// story that never says "mistake" ranked 9th of 25 for "describe a time you made
/// a mistake". Measured on questions never used for tuning, keywords alone picked
/// the right story first for 2 of 12; the model combined with keywords and theme
/// headings did so for 8 of 12 and had it in the top three for 10.
///
/// Runs entirely on the Mac — nothing is sent anywhere — and needs Apple
/// Intelligence enabled. When it is unavailable the listener falls back to
/// keyword matching.
@MainActor
final class StoryPicker {

    struct Pick {
        let sections: [Int]
        let competency: String
        let seconds: Double
    }

    private var instructions = ""
    private var codeToSection: [String: Int] = [:]
    /// A prewarmed session for the next question. Each question gets a fresh one:
    /// reusing a session grows its transcript until it overflows the context.
    private var readySession: LanguageModelSession?

    static var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    static var unavailableReason: String {
        switch SystemLanguageModel.default.availability {
        case .available:
            return ""
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Apple Intelligence is off"
        case .unavailable(.deviceNotEligible):
            return "this Mac cannot run Apple's on-device model"
        case .unavailable(.modelNotReady):
            return "Apple's on-device model is still downloading"
        case .unavailable:
            return "Apple's on-device model is unavailable"
        }
    }

    // MARK: - Catalog

    func setScript(_ script: ParsedScript) {
        // Stories are listed under letter codes with the document's own numbering
        // stripped from titles. With numeric ids the model confused "1. Subfeed"
        // with id 1 and kept answering with the self-introduction.
        var entries: [(code: String, section: Int, title: String, theme: String, lead: String)] = []
        for (index, section) in script.sections.enumerated()
        where section.wordCount > 0 && !section.title.isEmpty {
            let title = section.title.replacingOccurrences(
                of: #"^\s*\d+\s*[.)]\s*"#, with: "", options: .regularExpression
            )
            var lead = section.body.components(separatedBy: "\n").first ?? ""
            if lead.lowercased().hasPrefix("lead:") { lead = String(lead.dropFirst(5)) }
            entries.append((Self.code(entries.count), index, title, section.groupLabel,
                            lead.trimmingCharacters(in: .whitespaces)))
        }
        codeToSection = Dictionary(uniqueKeysWithValues: entries.map { ($0.code, $0.section) })

        // The model has a 4,096-token context. Shorten each story's summary until
        // the catalog fits comfortably, rather than failing on a long script.
        for leadWords in [38, 22, 12, 0] {
            let lines = entries.map { entry -> String in
                let theme = entry.theme.isEmpty ? "" : " (theme: \(entry.theme))"
                let lead = entry.lead.split(separator: " ").prefix(leadWords).joined(separator: " ")
                return "[\(entry.code)] \(entry.title)\(theme)" + (lead.isEmpty ? "" : ": \(lead)")
            }
            instructions = Self.instructions(catalog: lines.joined(separator: "\n"))
            if instructions.count / 4 < 2_600 { break }
        }
        prepareSession()
    }

    private static func instructions(catalog: String) -> String {
        """
        You help a job candidate during a live interview. Pick which of their prepared stories best answers what the interviewer just said.
        First decide what the question is really testing, then pick the stories that demonstrate exactly that. Match on meaning, not on shared words: a question about a mistake or a regret is answered by a story about failure.
        Use the self-introduction story only when asked to introduce yourself, and the questions-to-ask entry only when invited to ask questions.
        Stories:
        \(catalog)
        """
    }

    private static func code(_ n: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return n < 26 ? String(letters[n]) : String(letters[n / 26 - 1]) + String(letters[n % 26])
    }

    private func prepareSession() {
        guard Self.isAvailable, !codeToSection.isEmpty else {
            readySession = nil
            return
        }
        let session = LanguageModelSession(instructions: instructions)
        session.prewarm()
        readySession = session
    }

    // MARK: - Asking

    func pick(for utterance: String) async -> Pick? {
        guard Self.isAvailable, !codeToSection.isEmpty else { return nil }
        let session = readySession ?? LanguageModelSession(instructions: instructions)
        readySession = nil
        defer { prepareSession() }

        let start = Date()
        do {
            let response = try await session.respond(
                to: "The interviewer said: \"\(utterance)\"",
                generating: StoryChoice.self,
                options: GenerationOptions(temperature: 0)
            )
            var seen = Set<Int>()
            let sections = response.content.storyCodes
                .compactMap { codeToSection[$0.uppercased()] }
                .filter { seen.insert($0).inserted }
            return Pick(
                sections: sections,
                competency: response.content.competency,
                seconds: Date().timeIntervalSince(start)
            )
        } catch {
            return nil
        }
    }
}
