import Foundation
import NaturalLanguage

/// Maps a spoken question to the script section that answers it — Feature 2.
///
/// Two tiers, because each covers the other's blind spot:
///
///   1. **Lexical (BM25 + coverage).** Always available, instant, offline
///      forever. Strong when the question reuses your wording.
///   2. **Semantic (`NLContextualEmbedding`).** Catches paraphrases that share
///      no words — "so what brought you here?" → *Why do you want this role?*
///      Degrades silently to tier 1 if the model assets are unavailable.
///
/// The firing rule is deliberately strict: the winner must clear an absolute
/// threshold *and* beat the runner-up by a margin. Ambiguity produces no jump.
/// Jumping to the wrong answer mid-conversation is far more disruptive than
/// leaving you where you are, so the matcher's default is to do nothing.
final class QuestionMatcher {

    struct Match {
        let sectionIndex: Int
        let title: String
        let score: Double
        let runnerUpScore: Double
    }

    /// Per-section score breakdown, for tuning and diagnostics.
    struct Breakdown {
        let sectionIndex: Int
        let title: String
        let lexical: Double
        let semantic: Double?
        let blended: Double
    }

    /// Minimum blended score to jump at all.
    ///
    /// Calibrated against two labelled sets: a small purpose-built Q&A script
    /// and a real 30-section prep document. On the latter, genuine questions
    /// scored 0.61-0.89 and meeting chit-chat 0.42-0.63, so the threshold sits
    /// just above the noise ceiling.
    var acceptThreshold = 0.65

    /// Minimum lead over the second-best section.
    ///
    /// A jump needs a clear win. A close call is not discarded — it is offered
    /// as a suggestion instead — so this can be strict: every wrong jump measured
    /// on a real document came from a lead under 0.04, and the right answer in
    /// those cases was second.
    private let requiredMargin = 0.04

    /// Independent floor on the lexical tier.
    ///
    /// Measurement showed the semantic tier scores 0.81-0.95 on *everything*,
    /// including "sorry my camera is being weird today" — mean-pooled contextual
    /// embeddings recognise "English sentence about a person", not topic. It
    /// ranks the right section to the top reliably, but it cannot say whether
    /// any section applies at all. Lexical overlap can: genuine chit-chat scores
    /// 0.00 against every section. So semantic decides *which*, lexical decides
    /// *whether*, and a jump needs both.
    private let lexicalFloor = 0.30

    /// Blend weight for the lexical tier; the remainder goes to semantic.
    /// 0.45 measured as the best separation between true and false positives.
    private let lexicalWeight = 0.45

    private struct Document {
        let sectionIndex: Int
        let title: String
        /// Theme heading the section sits under, matched against the competency
        /// the on-device model names.
        var groupLabel: String = ""
        /// Used to recognise a duplicate of the winner rather than a rival.
        /// Tokens from heading + triggers + opening sentences.
        let tokens: [String]
        let termFrequency: [String: Int]
        var vector: [Double]?
    }

    private var documents: [Document] = []
    private var documentFrequency: [String: Int] = [:]
    private var averageLength: Double = 1
    private var embedding: NLContextualEmbedding?

    private(set) var semanticEnabled = false

    /// Words too common to signal topic. Kept small on purpose — over-filtering
    /// hurts more than it helps once BM25's idf is doing the same job.
    private static let stopWords: Set<String> = [
        "a", "an", "the", "is", "are", "was", "were", "be", "been", "am",
        "do", "does", "did", "can", "could", "would", "should", "will",
        "of", "to", "in", "on", "for", "with", "at", "by", "from", "as",
        "and", "or", "but", "if", "so", "that", "this", "these", "those",
        "you", "your", "yours", "me", "my", "i", "we", "our", "us", "it",
        "just", "like", "um", "uh", "okay", "ok", "yeah", "well", "sure",
        // Interview scaffolding. "Tell me about a time you…" prefixes most
        // behavioural questions, so these words identify nothing — yet left in,
        // they let any section sharing the boilerplate outrank the section that
        // actually holds the answer.
        "tell", "about", "time", "times", "describe", "example", "situation",
        "give", "walk", "share", "talk", "story", "thing", "something",
        "someone", "please", "maybe", "kind", "sort", "bit", "lot",
        // Question words ("what", "how") are deliberately NOT here. Removing them
        // was measured: it let a single rare word like "deadline" dominate again
        // and produced wrong jumps on full questions. The fragment problem they
        // seemed to cause is solved instead by matching whole turns.
    ]

    /// Collapses inflected forms so the lexical tier can match them.
    ///
    /// Strips a suffix rather than truncating to a fixed prefix. The previous
    /// four-letter truncation made "competing" and "company" the same token
    /// (`comp`), so the most distinctive word in "competing priorities with a
    /// tight deadline" matched half the document and carried almost no weight.
    /// Suffix stripping keeps them apart while still joining the forms that must
    /// meet: failed/failure, prioritize/priorities/prioritization,
    /// influence/influenced, competing/competed.
    static func stem(_ token: String) -> String {
        guard token.count > 4 else { return token }
        var word = token

        for suffix in suffixes where word.hasSuffix(suffix) {
            // Never reduce "process" to "proces" or "business" to "busines".
            if suffix == "s", word.hasSuffix("ss") { break }
            let remaining = word.count - suffix.count
            guard remaining >= 3 else { continue }
            word = String(word.dropLast(suffix.count))
            break
        }
        // A trailing "e" separates influence/influenced and change/changed.
        if word.count > 4, word.hasSuffix("e") { word = String(word.dropLast()) }
        return word
    }

    /// Longest first, so "prioritization" loses "ization" rather than "n".
    private static let suffixes = [
        "izations", "ization", "izing", "ized", "izes", "ize",
        "isations", "isation", "ising", "ised", "ises", "ise",
        "ations", "ation", "ments", "ment", "nesses", "ness",
        "ings", "ing", "ions", "ion", "ures", "ure",
        "ies", "ied", "ed", "es", "ly", "s", "y",
        // No "er"/"ers": "manager" is not "managing", and collapsing them sent
        // "managing competing priorities" to a story about feedback from a manager.
    ]

    /// Normalize, drop stopwords, then stem.
    private static func tokens(_ text: String) -> [String] {
        TextNormalizer.tokenize(text)
            .filter { !stopWords.contains($0) }
            .map(stem)
    }

    // MARK: - Index

    func index(_ script: ParsedScript) {
        documents = []
        documentFrequency = [:]

        for (i, section) in script.sections.enumerated() {
            // Structural headings with no body ("3 · The stories") are useful
            // signposts but there is nothing to read there, so jumping to one
            // would strand you on an empty screen.
            guard section.wordCount > 0 else { continue }

            // When a section declares triggers, those *are* the question
            // phrasings and nothing else should dilute them. Mixing in body prose
            // measurably pulled unrelated stories above the right one, because a
            // 700-word answer shares far more incidental vocabulary with a
            // question than a five-word trigger list does.
            var parts = [section.title]
            if section.triggers.isEmpty {
                // No hand-written triggers: lean on the theme heading this section
                // sits under, plus the opening of the answer, which usually
                // restates the situation.
                parts.append(section.groupLabel)
                parts.append(Self.openingSentences(of: section.body, count: 4))
            } else {
                parts.append(contentsOf: section.triggers)
            }

            let tokens = Self.tokens(parts.joined(separator: " "))
            guard !tokens.isEmpty else { continue }

            var termFrequency: [String: Int] = [:]
            for token in tokens { termFrequency[token, default: 0] += 1 }
            for term in Set(tokens) { documentFrequency[term, default: 0] += 1 }

            documents.append(Document(
                sectionIndex: i,
                title: section.title,
                groupLabel: section.groupLabel,
                tokens: tokens,
                termFrequency: termFrequency,
                vector: nil
            ))
        }

        averageLength = documents.isEmpty
            ? 1
            : Double(documents.reduce(0) { $0 + $1.tokens.count }) / Double(documents.count)

        buildVectors(from: script)
    }

    private static func openingSentences(of body: String, count: Int) -> String {
        var sentences: [String] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = body
        tokenizer.enumerateTokens(in: body.startIndex..<body.endIndex) { range, _ in
            sentences.append(String(body[range]))
            return sentences.count < count
        }
        return sentences.joined(separator: " ")
    }

    // MARK: - Semantic tier

    /// Loads the embedding model. Failure is not fatal — lexical matching alone
    /// still works, so this reports rather than throws.
    func prepareSemanticTier() async -> Bool {
        guard let model = NLContextualEmbedding(language: .english) else {
            return false
        }
        if !model.hasAvailableAssets {
            // Downloaded over the air on first use.
            guard let result = try? await model.requestAssets(), result == .available else {
                return false
            }
        }
        do {
            try model.load()
        } catch {
            return false
        }
        embedding = model
        semanticEnabled = true
        return true
    }

    private func buildVectors(from script: ParsedScript) {
        guard semanticEnabled else { return }
        for i in documents.indices {
            let section = script.sections[documents[i].sectionIndex]
            let text = ([section.title] + section.triggers).joined(separator: ". ")
            documents[i].vector = vector(for: text)
        }
    }

    /// Mean-pooled token vectors. Crude next to a purpose-built sentence encoder,
    /// but the texts here are single questions, where pooling holds up well.
    private func vector(for text: String) -> [Double]? {
        guard let embedding, !text.isEmpty,
              let result = try? embedding.embeddingResult(for: text, language: .english)
        else { return nil }

        var sum: [Double] = []
        var count = 0
        result.enumerateTokenVectors(in: text.startIndex..<text.endIndex) { tokenVector, _ in
            if sum.isEmpty {
                sum = tokenVector
            } else {
                for i in 0..<min(sum.count, tokenVector.count) { sum[i] += tokenVector[i] }
            }
            count += 1
            return true
        }
        guard count > 0, !sum.isEmpty else { return nil }

        var norm = 0.0
        for i in sum.indices {
            sum[i] /= Double(count)
            norm += sum[i] * sum[i]
        }
        norm = sqrt(norm)
        guard norm > 0 else { return nil }
        for i in sum.indices { sum[i] /= norm }
        return sum
    }

    private static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot = 0.0
        for i in a.indices { dot += a[i] * b[i] }
        // Vectors are pre-normalized, so the dot product is already the cosine.
        return max(0, min(1, dot))
    }

    /// Words that open a question.
    private static let questionWords: Set<String> = [
        "what", "whats", "why", "how", "when", "where", "which", "who", "whose",
    ]

    /// Verbs that open a request for a story.
    private static let promptVerbs: Set<String> = [
        "tell", "describe", "walk", "give", "explain", "share", "talk", "discuss",
        "anything", "any",
    ]

    /// Frames that mark a behavioural question wherever they appear. Strong
    /// enough to override the logistics filter: "a time you had to follow up" is
    /// a real question even though it mentions a follow-up.
    private static let behaviouralFrames = [
        " a time ", " an example ", " a situation ", " an instance ",
    ]

    /// Frames that make an utterance question-shaped but say nothing about its
    /// subject, so they must not override the logistics filter — "walk me through
    /// your screen" is about the call, "walk me through your background" is not.
    private static let softFrames = [
        " hear about ", " curious about ", " walk me through ", " talk me through ",
    ]

    /// Vocabulary of running a call rather than of an interview question.
    private static let logisticsPhrases = [
        " follow up ", " next steps ", " time works ", " schedule ", " calendar ",
        " screen ", " slides ", " hear me ", " see me ", " camera ", " mic ",
        " microphone ", " audio ", " connection ", " lagging ", " frozen ", " froze ",
        " weekend ", " morning ", " afternoon ", " evening ", " weather ",
        " coffee ", " lunch ", " background noise ", " minutes left ",
    ]

    /// Auxiliaries that open a yes/no question.
    private static let questionAuxiliaries: Set<String> = [
        "do", "did", "does", "have", "has", "are", "is", "was", "were",
        "can", "could", "would", "will", "should",
    ]

    /// Whether an utterance is shaped like a question at all.
    ///
    /// This is independent of the script, which is what makes it useful. Without
    /// hand-written triggers the scores of a real question and a pleasantry
    /// overlap — "thanks for taking the time today" scored 0.69 against a section,
    /// higher than several correct answers — so no threshold separates them.
    /// Their grammar does: an interviewer's question opens with a question word,
    /// a prompt verb, or an auxiliary. Small talk does not.
    private static func looksLikeQuestion(_ utterance: String) -> Bool {
        let tokens = TextNormalizer.tokenize(utterance)
        guard !tokens.isEmpty else { return false }
        let text = " " + tokens.joined(separator: " ") + " "
        let isBehavioural = behaviouralFrames.contains { text.contains($0) }

        // "What time works for a follow up?" and "how has your morning been" are
        // shaped like questions, but they are about the call, not your stories.
        // A behavioural frame overrides this: "a time you had to follow up" is real.
        if !isBehavioural, logisticsPhrases.contains(where: { text.contains($0) }) {
            return false
        }

        if utterance.contains("?") { return true }

        // A question word can trail slightly — "so tell me, what would you do".
        if tokens.prefix(5).contains(where: { questionWords.contains($0) }) { return true }
        if tokens.prefix(3).contains(where: { promptVerbs.contains($0) }) { return true }
        if questionAuxiliaries.contains(tokens[0]) { return true }

        // Behavioural questions often open with neither: "I'd love to hear about a
        // time…", "I'm curious about a situation where…". Their shape is the
        // "a time / an example / a situation" frame itself. "The time" is not
        // included, so "thanks for taking the time today" still fails.
        return isBehavioural || softFrames.contains { text.contains($0) }
    }

    // MARK: - Matching

    /// Scores an utterance against every section. Returns nil when nothing wins
    /// clearly enough to be worth moving the script.
    func match(_ utterance: String) -> Match? {
        guard !documents.isEmpty else { return nil }

        // Gate on the raw utterance. Filtering stopwords first would reject
        // "what drew you to us" — five words, one content token — even though it
        // is a listed trigger.
        let rawTokens = TextNormalizer.tokenize(utterance)
        guard rawTokens.count >= 3 else { return nil }
        guard Self.looksLikeQuestion(utterance) else { return nil }
        let queryTokens = Self.tokens(utterance)

        let queryVector = semanticEnabled ? vector(for: utterance) : nil

        var scored = breakdowns(queryTokens: queryTokens, queryVector: queryVector)
        scored.sort { $0.blended > $1.blended }
        guard let best = scored.first else { return nil }

        // Measure the lead over the best *different* section, not simply the
        // second row. A script that repeats a heading — the same question
        // answered twice — produced two identical top scores, a margin of
        // exactly zero, and no jump at all: the rule read two copies of the right
        // answer as an ambiguity it had to refuse.
        let rival = scored.dropFirst().first { !Self.sameTopic($0.title, best.title) }
        let runnerUp = rival?.blended ?? 0

        guard best.blended >= acceptThreshold,
              best.lexical >= lexicalFloor,
              best.blended - runnerUp >= requiredMargin
        else { return nil }

        return Match(
            sectionIndex: best.sectionIndex,
            title: best.title,
            score: best.blended,
            runnerUpScore: runnerUp
        )
    }

    /// Two rows are the same topic when their titles match once numbering and
    /// punctuation are stripped — "14. Path-to-Feed" and "Path-to-Feed".
    private static func sameTopic(_ lhs: String, _ rhs: String) -> Bool {
        let left = TextNormalizer.tokenize(lhs)
        let right = TextNormalizer.tokenize(rhs)
        guard !left.isEmpty, !right.isEmpty else { return false }
        let shared = Set(left).intersection(Set(right)).count
        return Double(shared) / Double(min(left.count, right.count)) >= 0.8
    }

    private func breakdowns(queryTokens: [String], queryVector: [Double]?) -> [Breakdown] {
        documents.map { document in
            let lexical = lexicalScore(query: queryTokens, document: document)
            let semantic: Double? = {
                guard let queryVector, let documentVector = document.vector else { return nil }
                return Self.cosine(queryVector, documentVector)
            }()
            let blended = semantic.map {
                lexicalWeight * lexical + (1 - lexicalWeight) * $0
            } ?? lexical
            return Breakdown(
                sectionIndex: document.sectionIndex, title: document.title,
                lexical: lexical, semantic: semantic, blended: blended
            )
        }
    }

    /// Diagnostic entry point: full ranking with components, no thresholds applied.
    func debugScores(_ utterance: String) -> [Breakdown] {
        let queryTokens = Self.tokens(utterance)
        let queryVector = semanticEnabled ? vector(for: utterance) : nil
        return breakdowns(queryTokens: queryTokens, queryVector: queryVector)
            .sorted { $0.blended > $1.blended }
    }

    // MARK: - Combined with the on-device model

    /// Whether any part of a turn is shaped like a question. Checked before
    /// asking the model, which on its own treated most small talk as questions.
    func isQuestion(turn chunks: [String]) -> Bool {
        Self.windows(for: chunks).contains {
            TextNormalizer.tokenize($0).count >= 3 && Self.looksLikeQuestion($0)
        }
    }

    /// Ranks sections by combining three signals, each covering the others' gaps:
    /// the model's picks (meaning), the keyword score (exact vocabulary), and a
    /// match between the competency the model names and the theme heading a
    /// story sits under.
    ///
    /// Weights were compared on questions never used for tuning and were stable
    /// across variations: model rank 1.0 / 0.6 / 0.35, keyword score x1.0, theme
    /// match +0.5. Right first 8/12 and in the top three 10/12, against 2/12 and
    /// 3/12 for keywords alone.
    func ranked(
        turn chunks: [String], modelSections: [Int], competency: String, limit: Int = 3
    ) -> [Match] {
        guard !documents.isEmpty else { return [] }

        // Keyword score per section: the best across the turn's windows.
        var keyword: [Int: Double] = [:]
        for window in Self.windows(for: chunks) {
            let vector = semanticEnabled ? vector(for: window) : nil
            for b in breakdowns(queryTokens: Self.tokens(window), queryVector: vector)
            where b.blended > (keyword[b.sectionIndex] ?? -1) {
                keyword[b.sectionIndex] = b.blended
            }
        }

        let modelBonus = [1.0, 0.6, 0.35]
        let competencyStems = Set(TextNormalizer.tokenize(competency).map(Self.stem))

        var scored: [(document: Document, score: Double)] = []
        for document in documents {
            let keywordScore = keyword[document.sectionIndex] ?? 0
            var score = keywordScore
            if let rank = modelSections.firstIndex(of: document.sectionIndex),
               rank < modelBonus.count {
                score += modelBonus[rank]
            }
            let themeStems = Set(TextNormalizer.tokenize(document.groupLabel).map(Self.stem))
            if !competencyStems.isEmpty, !competencyStems.isDisjoint(with: themeStems) {
                score += 0.5
            }
            scored.append((document, score))
        }
        scored.sort { $0.score > $1.score }

        // Nothing credible: the model chose nothing and no keywords line up. Better
        // to leave the script where it is than move it to an unrelated story.
        guard let best = scored.first,
              modelSections.contains(best.document.sectionIndex)
                || (keyword[best.document.sectionIndex] ?? 0) >= suggestionFloor
        else { return [] }

        var picked: [Match] = []
        for (document, score) in scored {
            guard !picked.contains(where: { Self.sameTopic($0.title, document.title) }) else { continue }
            picked.append(Match(sectionIndex: document.sectionIndex, title: document.title,
                                score: score, runnerUpScore: 0))
            if picked.count == limit { break }
        }
        return picked
    }

    // MARK: - Whole turns

    /// Live speech arrives as finalized chunks, and matching each on its own let
    /// a fragment jump before the question was finished: "Can you walk me
    /// through" went to a story titled "Leading Through…" on its own. A turn is
    /// matched once the speaker stops, over the whole turn and over each trailing
    /// run of chunks long enough to stand alone — the question is usually at the
    /// end, after "okay, great, let's move on".
    static func windows(for chunks: [String]) -> [String] {
        var result: [String] = []
        for start in chunks.indices {
            let text = chunks[start...].joined(separator: " ")
            if start == 0 || TextNormalizer.tokenize(text).count >= minimumWindowWords {
                result.append(text)
            }
        }
        return result
    }

    /// A trailing window shorter than this is too small to trust on its own.
    private static let minimumWindowWords = 7

    /// Best confident match across a turn's windows.
    func match(turn chunks: [String]) -> Match? {
        Self.windows(for: chunks)
            .compactMap { match($0) }
            .max { $0.score < $1.score }
    }

    /// Suggestions across a turn's windows: best score per section, one per topic.
    func suggestions(turn chunks: [String], limit: Int = 3) -> [Match] {
        var best: [Int: Match] = [:]
        for window in Self.windows(for: chunks) {
            for candidate in suggestions(for: window, limit: limit)
            where candidate.score > (best[candidate.sectionIndex]?.score ?? -1) {
                best[candidate.sectionIndex] = candidate
            }
        }
        var picked: [Match] = []
        for candidate in best.values.sorted(by: { $0.score > $1.score }) {
            guard !picked.contains(where: { Self.sameTopic($0.title, candidate.title) }) else { continue }
            picked.append(candidate)
            if picked.count == limit { break }
        }
        return picked
    }

    /// The closest sections to a question the matcher is not sure enough to jump
    /// for, best first, one per topic.
    ///
    /// Jumping and suggesting have opposite costs. A wrong jump moves the script
    /// away from the answer you are halfway through; a wrong suggestion is simply
    /// not clicked. So suggestions can use a far lower bar — measured on a real
    /// document, lowering the *jump* threshold to catch near misses doubled the
    /// wrong jumps, while the right answer was already ranked first or second.
    func suggestions(for utterance: String, limit: Int = 3) -> [Match] {
        guard !documents.isEmpty,
              TextNormalizer.tokenize(utterance).count >= 3,
              Self.looksLikeQuestion(utterance)
        else { return [] }

        let queryVector = semanticEnabled ? vector(for: utterance) : nil
        let ranked = breakdowns(queryTokens: Self.tokens(utterance), queryVector: queryVector)
            .sorted { $0.blended > $1.blended }

        var picked: [Breakdown] = []
        for candidate in ranked where candidate.blended >= suggestionFloor
            && candidate.lexical >= suggestionLexicalFloor {
            guard !picked.contains(where: { Self.sameTopic($0.title, candidate.title) }) else { continue }
            picked.append(candidate)
            if picked.count == limit { break }
        }

        let runnerUp = picked.count > 1 ? picked[1].blended : 0
        return picked.map {
            Match(sectionIndex: $0.sectionIndex, title: $0.title,
                  score: $0.blended, runnerUpScore: runnerUp)
        }
    }

    /// Low on purpose: a suggestion is shown, never acted on.
    private let suggestionFloor = 0.50
    /// Still requires some shared vocabulary, so a question about something the
    /// script never covers produces no list rather than three unrelated stories.
    private let suggestionLexicalFloor = 0.15

    /// BM25 blended with idf-weighted term coverage.
    ///
    /// Coverage must be weighted by how discriminating each word is. Counting
    /// query words equally means "tell me about a time you failed" scores 3/4
    /// against any section containing "tell", "about" and "time" — while missing
    /// **failed**, the only word that identifies which story to jump to. Measured
    /// on a real 30-section document, that ranked the correct section out of the
    /// top three and put unrelated stories above it.
    ///
    /// Weighting by idf makes the rare word carry the decision and the
    /// interview boilerplate carry almost nothing.
    private func lexicalScore(query: [String], document: Document) -> Double {
        let k1 = 1.2
        let b = 0.75
        let documentCount = Double(documents.count)
        let length = Double(document.tokens.count)

        var bm25 = 0.0
        var matchedWeight = 0.0
        var totalWeight = 0.0

        for term in Set(query) {
            let df = Double(documentFrequency[term] ?? 0)
            // A term in no document still counts toward the denominator: an
            // utterance full of words absent from the script should score low.
            let idf = log(1 + (documentCount - df + 0.5) / (df + 0.5))
            totalWeight += idf

            guard let frequency = document.termFrequency[term] else { continue }
            matchedWeight += idf
            let tf = Double(frequency)
            bm25 += idf * (tf * (k1 + 1)) / (tf + k1 * (1 - b + b * length / averageLength))
        }

        let coverage = totalWeight > 0 ? matchedWeight / totalWeight : 0
        // Squash BM25 into 0-1 so the two halves are commensurable.
        let squashed = bm25 / (bm25 + 4.0)
        return 0.5 * coverage + 0.5 * squashed
    }
}
