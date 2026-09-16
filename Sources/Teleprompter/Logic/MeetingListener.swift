import AVFoundation
import Foundation
import Speech

/// Listens to the meeting audio, transcribes it on-device, and reports which
/// script section answers the question that was just asked — Feature 2.
///
/// Structurally a mirror of `FlowController`: same transcriber pipeline, a
/// different source (system audio rather than mic) and a different consumer
/// (a question matcher rather than a position tracker). That symmetry is the
/// payoff of capturing the two voices separately — no diarization anywhere.
@MainActor
final class MeetingListener {

    private let source = SystemAudioSource()
    private let pipeline = TranscriberPipeline()
    private let matcher = QuestionMatcher()
    private let picker = StoryPicker()
    /// Incremented per question, so a slow answer to an older question is
    /// discarded instead of moving the script after a newer one.
    private var questionSerial = 0

    private(set) var isActive = false

    /// Finalized chunks of what the other person is saying right now.
    private var turnChunks: [String] = []
    private var turnEnd: DispatchWorkItem?
    /// Silence that ends a turn. The recognizer finalizes several chunks inside
    /// one spoken question, with gaps well under a second between them.
    private let turnGap: TimeInterval = 1.3
    private(set) var semanticTierReady = false

    /// Fires only when a question clears both matcher gates.
    var onQuestion: ((QuestionMatcher.Match) -> Void)?
    /// The closest sections when no answer is clear enough to jump to.
    var onSuggestions: (([QuestionMatcher.Match]) -> Void)?
    /// A question was heard and the on-device model is working on it.
    var onThinking: (() -> Void)?
    /// What the model concluded, for the diagnostics line.
    var onModelResult: ((_ competency: String, _ seconds: Double) -> Void)?

    /// Whether answers come from the on-device model or from keywords alone.
    var usesOnDeviceModel: Bool { StoryPicker.isAvailable }
    var modelUnavailableReason: String { StoryPicker.unavailableReason }
    var onStatus: ((String?) -> Void)?
    /// Latest transcript of the other person, for the debug overlay.
    var onTranscript: ((String) -> Void)?

    /// Consulted before firing — the caller vetoes jumps while you are talking.
    var shouldAcceptJump: (() -> Bool)?

    init() {
        // Final chunks are collected into a turn; volatile text only shows that
        // the speaker is still talking, which keeps the turn open.
        pipeline.onFinal = { [weak self] text in
            self?.appendToTurn(text)
        }
        pipeline.onVolatile = { [weak self] text in
            self?.onTranscript?(text)
            self?.keepTurnOpen()
        }
        pipeline.onStatusChange = { [weak self] status in
            switch status {
            case .installingAssets(let fraction):
                self?.onStatus?("Downloading speech model… \(Int(fraction * 100))%")
            case .failed(let message):
                self?.onStatus?("Meeting audio unavailable — \(message)")
            case .running, .idle:
                self?.onStatus?(nil)
            }
        }
    }

    func setScript(_ script: ParsedScript) {
        matcher.acceptThreshold = Settings.shared.matchThreshold
        matcher.index(script)
        picker.setScript(script)
    }

    private func appendToTurn(_ text: String) {
        onTranscript?(text)
        turnChunks.append(text)
        // A long monologue: only the recent part can contain the question.
        if turnChunks.count > 8 { turnChunks.removeFirst(turnChunks.count - 8) }
        scheduleTurnEnd()
    }

    private func keepTurnOpen() {
        guard !turnChunks.isEmpty else { return }
        scheduleTurnEnd()
    }

    private func scheduleTurnEnd() {
        turnEnd?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finishTurn() }
        turnEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + turnGap, execute: work)
    }

    /// The speaker has paused: match the turn once, as a whole.
    private func finishTurn() {
        let chunks = turnChunks
        turnChunks = []
        turnEnd = nil
        guard !chunks.isEmpty else { return }

        // Something said while you are mid-answer is backchannel: neither a jump
        // nor a reason to put suggestions in front of you.
        guard shouldAcceptJump?() ?? true else { return }
        matcher.acceptThreshold = Settings.shared.matchThreshold

        guard matcher.isQuestion(turn: chunks) else { return }

        guard StoryPicker.isAvailable else {
            // Keyword matching only.
            if let match = matcher.match(turn: chunks) {
                onQuestion?(match)
                return
            }
            let candidates = matcher.suggestions(turn: chunks)
            if !candidates.isEmpty { onSuggestions?(candidates) }
            return
        }

        questionSerial += 1
        let serial = questionSerial
        onThinking?()

        Task { @MainActor [weak self] in
            guard let self else { return }
            let pick = await self.picker.pick(for: chunks.joined(separator: " "))

            // Two seconds have passed. Drop the result if a newer question has
            // arrived, answer mode was switched off, or you have started talking.
            guard serial == self.questionSerial, self.isActive,
                  self.shouldAcceptJump?() ?? true
            else { return }

            if let pick { self.onModelResult?(pick.competency, pick.seconds) }
            let ranked = self.matcher.ranked(
                turn: chunks,
                modelSections: pick?.sections ?? [],
                competency: pick?.competency ?? ""
            )
            if !ranked.isEmpty { self.onSuggestions?(ranked) }
        }
    }

    /// Returns an error message on failure; nil on success.
    func start(script: ParsedScript) async -> String? {
        guard !isActive else { return nil }

        if let unavailable = await TranscriberPipeline.availability(for: .current) {
            return unavailable
        }

        onStatus?("Preparing question matching…")
        // Semantic tier is optional: it improves which section wins, and the
        // lexical tier still decides whether to fire at all.
        semanticTierReady = await matcher.prepareSemanticTier()
        setScript(script)

        let transcriber = pipeline.makeTranscriber()
        do {
            try await pipeline.prepareAssets(for: transcriber)
        } catch {
            return "Could not install the speech model: \(error.localizedDescription)"
        }

        guard let format = await TranscriberPipeline.preferredFormat(for: transcriber) else {
            return "No compatible audio format for on-device speech recognition."
        }

        do {
            let stream = try source.start(outputFormat: format)
            try await pipeline.start(transcriber: transcriber, inputSequence: stream)
        } catch {
            source.stop()
            return error.localizedDescription
        }

        isActive = true
        onStatus?(nil)
        return nil
    }

    func stop() {
        turnEnd?.cancel()
        turnEnd = nil
        turnChunks = []
        guard isActive else { return }
        pipeline.stop()
        source.stop()
        isActive = false
        onStatus?(nil)
    }
}
