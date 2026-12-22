import Foundation

/// Headless replay of the voice loop's decisions, faster than real time and with no microphone,
/// model download or network. It feeds transcripts word by word (as a streaming recognizer
/// would) through the same wake, endpoint and addressee code the app runs, and reports the four
/// numbers that used to be retuned blind: wake recall, false wakes on mentions, early cut-offs
/// and endpoint delay.
///
/// The test suite runs it against `Resources/Shared/voice-regression-corpus.json` and fails when
/// a number gets worse, so threshold changes are measured instead of guessed. The optional audio
/// layer speaks the wake corpus with the system voice and runs it through the bundled recognizer
/// (`Benson --voice-regression --audio`); it needs an optimized build to be fast.
public enum VoiceRegressionHarness {

    // MARK: - Corpus

    public struct Corpus: Decodable, Sendable {
        public struct WakeCase: Decodable, Sendable {
            public let id: String
            public let text: String
            public let command: String?
            /// False for cases that only make sense as text (recognizer spellings such as
            /// "a benson" or "Bensen"); the audio layer skips them.
            public let speak: Bool?
        }
        public struct Utterance: Decodable, Sendable {
            public let id: String
            /// "complete", "deictic", "instant", "thinkingPause" or "midPause".
            public let kind: String
            public let text: String
            /// Silence in ms between word i and word i+1.
            public let gapsMs: [Int]
        }
        public let schemaVersion: Int
        public let wakeWord: String
        public let wakePositives: [WakeCase]
        public let wakeNegatives: [WakeCase]
        public let utterances: [Utterance]
        public let sideConversation: [String]
        public let openMicCommands: [String]
    }

    public static let corpusFileName = "voice-regression-corpus.json"

    public static func decodeCorpus(_ data: Data) throws -> Corpus {
        try JSONDecoder().decode(Corpus.self, from: data)
    }

    // MARK: - Wake replay

    public struct WakeOutcome: Equatable, Sendable {
        public let id: String
        /// Whether Benson woke at any point while the transcript streamed in.
        public let woke: Bool
        /// Words heard when the wake fired (nil if it never did).
        public let wordsAtWake: Int?
        /// The command captured after the wake word, from the full transcript.
        public let command: String
    }

    /// Streams `text` word by word through the dormant wake decision.
    ///
    /// The wake fires on the first partial that addresses Benson, as it does live: later words
    /// cannot take it back. A deferred bare wake ("a benson") only fires when nothing follows it,
    /// exactly as the timer behaves in the app: more words cancel it.
    public static func replayWake(
        id: String,
        text: String,
        wakeWord: String,
        lexicon: VoiceLexicon.Resolved
    ) -> WakeOutcome {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return WakeOutcome(id: id, woke: false, wordsAtWake: nil, command: "") }
        for count in 1...words.count {
            let partial = words[0..<count].joined(separator: " ")
            if WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(partial) { continue }
            let decision = WakeAndSTTManager.classifyDormantWake(in: partial, wakeWord: wakeWord, lexicon: lexicon)
            let fires: Bool
            switch decision {
            case .direct:
                fires = true
            case .ambiguousBare:
                fires = (count == words.count)
            case .none:
                fires = false
            }
            guard fires else { continue }
            let command = WakeAndSTTManager.extractActiveCommand(
                fullText: text,
                wakeWord: wakeWord,
                capturedViaWakeWord: true,
                baseline: partial
            )
            return WakeOutcome(id: id, woke: true, wordsAtWake: count, command: command)
        }
        return WakeOutcome(id: id, woke: false, wordsAtWake: nil, command: "")
    }

    // MARK: - Endpoint replay

    public struct EndpointOutcome: Equatable, Sendable {
        public let id: String
        public let kind: String
        /// Index of the word after which the utterance was committed before it was finished
        /// (nil if it was not).
        public let cutAfterWord: Int?
        /// The cut happened right after a complete instant command ("open YouTube | and ..."):
        /// the instant part runs and the rest arrives as a follow-up.
        public let cutPrefixWasInstant: Bool
        /// Whether the rest of a cut sentence still reaches Benson (as a follow-up after an
        /// instant command, or as steering for a running task). Nil when there was no cut.
        public let remainderKept: Bool?
        /// Silence Benson waits after the final word before committing.
        public let finalDelayMs: Int
    }

    /// Replays one utterance against the endpoint policy: after each word, would the pause that
    /// follows it have ended the utterance?
    public static func replayEndpoint(
        _ utterance: Corpus.Utterance,
        usingEarlybird: Bool,
        lexicon: VoiceLexicon.Resolved,
        remainderDelaySeconds: Double = 2.5
    ) -> EndpointOutcome {
        let words = utterance.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let context = VoiceEndpointPolicy.Context(usingEarlybird: usingEarlybird)
        var cutAfter: Int?
        var cutPrefixWasInstant = false
        var remainderKept: Bool?
        if words.count >= 2 {
            for idx in 0..<(words.count - 1) {
                let partial = words[0...idx].joined(separator: " ")
                let gap = idx < utterance.gapsMs.count ? utterance.gapsMs[idx] : 0
                let target = VoiceEndpointPolicy.targetSilenceMs(for: partial, context: context, lexicon: lexicon)
                guard gap >= target else { continue }
                cutAfter = idx
                let remainder = words[(idx + 1)...].joined(separator: " ")
                cutPrefixWasInstant = VoiceEndpointPolicy.isCompleteInstantCommand(partial, lexicon: lexicon)
                if cutPrefixWasInstant {
                    // The instant command has already finished: the rest is an idle follow-up.
                    remainderKept = !WakeAndSTTManager.shouldDropOpenMicCommand(
                        remainder,
                        filterEnabled: true,
                        answerWindowOpen: false
                    )
                } else {
                    // A task is running: the rest arrives as a steering note.
                    remainderKept = OpenMicAddressee.allowsSteering(
                        remainder,
                        secondsSinceOwnCommand: remainderDelaySeconds,
                        lexicon: lexicon
                    )
                }
                break
            }
        }
        let finalDelay = VoiceEndpointPolicy.targetSilenceMs(for: utterance.text, context: context, lexicon: lexicon)
        return EndpointOutcome(
            id: utterance.id,
            kind: utterance.kind,
            cutAfterWord: cutAfter,
            cutPrefixWasInstant: cutPrefixWasInstant,
            remainderKept: remainderKept,
            finalDelayMs: finalDelay
        )
    }

    // MARK: - Voice hold ("wait", "no" while a task runs)

    public struct HoldOutcome: Equatable, Sendable {
        public let text: String
        /// The hold read the words as a correction or answer (Benson would re-plan when the steering note lands).
        public let redirected: Bool
        /// How long new actions waited, from the moment the hold started (0 when nothing started one). For a
        /// correction: until it ended, plus the longest wait for its steering note.
        public let heldMs: Int
    }

    /// Replays speech heard during a running task through `VoiceHoldPolicy`, ticking every 100 ms like the
    /// orchestrator. Speech starts at 0 ms (the voice-activity onset); the first word arrives `firstWordMs` later
    /// (recognizer delay), later words `gapsMs` apart (or `wordMs`), and the speaker counts as done
    /// `VoiceHoldPolicy.endOfSpeechSeconds` after the last word. The hold starts on the first word that
    /// `VoiceHoldPolicy.shouldStartHold` accepts; `holdStartsOnWords: false` replays the old rule, where the
    /// onset alone started it. `onsetMsAfterCommit`: the speech began this long after a command was committed.
    public static func replayVoiceHold(
        _ text: String,
        gapsMs: [Int] = [],
        wordMs: Int = 260,
        firstWordMs: Int = 350,
        wakeWord: String = "benson",
        wakeWordRequired: Bool = false,
        onsetMsAfterCommit: Int? = nil,
        holdStartsOnWords: Bool = true
    ) -> HoldOutcome {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var arrivals: [Int] = []
        var t = firstWordMs
        for i in 0..<words.count {
            arrivals.append(t)
            t += (i < gapsMs.count ? max(gapsMs[i], 0) : 0) + wordMs
        }
        let endMs = Int(VoiceHoldPolicy.endOfSpeechSeconds * 1000)
        var holdStart: Int? = holdStartsOnWords ? nil : 0
        var now = 0
        while now <= 20_000 {
            let heard = arrivals.filter { $0 <= now }.count
            let partial = words.prefix(heard).joined(separator: " ")
            let ended = heard == words.count && heard > 0 && now - arrivals[heard - 1] >= endMs
            guard let start = holdStart else {
                if VoiceHoldPolicy.shouldStartHold(heard: partial, onsetMsAfterCommit: onsetMsAfterCommit,
                                                   wakeWord: wakeWord, wakeWordRequired: wakeWordRequired) {
                    holdStart = now
                    continue
                }
                // The speech is over and never started a hold: nothing waited.
                if words.isEmpty || ended { return HoldOutcome(text: text, redirected: false, heldMs: 0) }
                now += 100
                continue
            }
            let heldMs = now - start
            switch VoiceHoldPolicy.decide(utterance: partial, heldMs: heldMs, ended: ended || (words.isEmpty && heldMs >= VoiceHoldPolicy.noWordsReleaseMs),
                                          wakeWord: wakeWord, wakeWordRequired: wakeWordRequired) {
            case .hold:
                now += 100
            case .release:
                return HoldOutcome(text: text, redirected: false, heldMs: heldMs)
            case .redirect:
                return HoldOutcome(text: text, redirected: true, heldMs: heldMs + Int(VoiceHoldPolicy.steeringGraceSeconds * 1000))
            }
        }
        return HoldOutcome(text: text, redirected: false, heldMs: now - (holdStart ?? now))
    }

    public struct HoldReport: Sendable {
        /// Speech not meant for Benson (side conversation, mentions of Benson) read as a correction.
        public let falseRedirects: [String]
        /// Holds of speech not meant for Benson: median and longest, in ms.
        public let notForBensonP50Ms: Int
        public let notForBensonMaxMs: Int
        public let notForBensonCount: Int
        /// New commands said mid-task (not corrections): how long they held actions. The steering path still
        /// picks them up when they end.
        public let commandsP50Ms: Int
        public let commandsMaxMs: Int
        public let commandRedirects: Int
        public let commandCount: Int
        /// Sound right after each corpus command that is no request: noise with no words, the command's last
        /// word heard again, a trailing "please" or "thanks", and noise later in the task. How many held
        /// actions, for how long in total and at most.
        public let noiseHolds: Int
        public let noiseCount: Int
        public let noiseTotalMs: Int
        public let noiseMaxMs: Int

        public var summary: String {
            "voice hold: \(falseRedirects.count)/\(notForBensonCount) false redirects on speech not meant for Benson, "
                + "held p50 \(notForBensonP50Ms) ms, max \(notForBensonMaxMs) ms; "
                + "mid-task commands held p50 \(commandsP50Ms) ms, max \(commandsMaxMs) ms (\(commandRedirects)/\(commandCount) read as corrections); "
                + "noise and command tails held \(noiseHolds)/\(noiseCount), \(noiseTotalMs) ms in all, max \(noiseMaxMs) ms"
        }
    }

    /// Sound that is no request, replayed after each corpus command (see `HoldReport.noiseHolds`):
    /// (text, onset ms after the command was committed).
    public static func noiseAfterCommands(_ corpus: Corpus) -> [(text: String, onsetMsAfterCommit: Int)] {
        var cases: [(text: String, onsetMsAfterCommit: Int)] = []
        for utterance in corpus.utterances {
            let lastWord = utterance.text.split(whereSeparator: { $0.isWhitespace }).last.map(String.init) ?? ""
            cases.append(("", 80))
            cases.append((lastWord, 150))
            cases.append(("please", 250))
            cases.append(("thanks", 400))
            cases.append(("", 2500))
        }
        return cases
    }

    /// False holds on the corpus: side conversation and wake-word mentions should carry on quickly and never
    /// read as a correction; noise and the tail of the command just given should hold nothing.
    /// `holdStartsOnWords: false` replays the old rule (a voice-activity onset started the hold).
    public static func holdReport(_ corpus: Corpus, holdStartsOnWords: Bool = true) -> HoldReport {
        let notForBenson = corpus.sideConversation + corpus.wakeNegatives.map(\.text)
        let others = notForBenson.map { replayVoiceHold($0, wakeWord: corpus.wakeWord, holdStartsOnWords: holdStartsOnWords) }
        let commands = corpus.utterances.map {
            replayVoiceHold($0.text, gapsMs: $0.gapsMs, wakeWord: corpus.wakeWord, holdStartsOnWords: holdStartsOnWords)
        }
        let noise = noiseAfterCommands(corpus).map {
            replayVoiceHold($0.text, wakeWord: corpus.wakeWord, onsetMsAfterCommit: $0.onsetMsAfterCommit, holdStartsOnWords: holdStartsOnWords)
        }
        let otherMs = others.map(\.heldMs).sorted()
        let commandMs = commands.map(\.heldMs).sorted()
        let noiseMs = noise.map(\.heldMs)
        return HoldReport(
            falseRedirects: others.filter(\.redirected).map(\.text),
            notForBensonP50Ms: percentile(otherMs, 0.5),
            notForBensonMaxMs: otherMs.last ?? 0,
            notForBensonCount: others.count,
            commandsP50Ms: percentile(commandMs, 0.5),
            commandsMaxMs: commandMs.last ?? 0,
            commandRedirects: commands.filter(\.redirected).count,
            commandCount: commands.count,
            noiseHolds: noiseMs.filter { $0 > 0 }.count,
            noiseCount: noise.count,
            noiseTotalMs: noiseMs.reduce(0, +),
            noiseMaxMs: noiseMs.max() ?? 0
        )
    }

    // MARK: - Report

    public struct KindStats: Equatable, Sendable {
        public let count: Int
        /// Cut mid-sentence where the first part goes to the model without the rest.
        public let earlyCuts: Int
        /// Cut right after a complete instant command; the instant part runs at once.
        public let instantSplits: Int
        /// Cuts (of either sort) after which the rest of the sentence would be thrown away.
        public let lostRemainders: Int
        public let delayP50Ms: Int
        public let delayP95Ms: Int

        public var earlyCutRate: Double {
            count == 0 ? 0 : Double(earlyCuts) / Double(count)
        }
    }

    public struct Report: Sendable {
        public let wakeRecall: Double
        public let missedWakeIDs: [String]
        public let wrongCommandIDs: [String]
        public let falseWakeIDs: [String]
        public let sideConversationDropped: Int
        public let sideConversationTotal: Int
        public let commandsWronglyDropped: [String]
        public let endpointByKind: [String: KindStats]
        public let cutUtteranceIDs: [String]
        public let lostRemainderIDs: [String]

        public var falseWakeCount: Int { falseWakeIDs.count }

        /// Plain-text summary for the test log and for release notes.
        public var summary: String {
            var lines: [String] = []
            lines.append(String(format: "wake recall: %.0f%% (%d missed)", wakeRecall * 100, missedWakeIDs.count))
            lines.append("wake command captured wrongly: \(wrongCommandIDs.count)")
            lines.append("false wakes on mentions: \(falseWakeIDs.count)")
            lines.append("side conversation dropped: \(sideConversationDropped)/\(sideConversationTotal)")
            lines.append("open-mic commands wrongly dropped: \(commandsWronglyDropped.count)")
            for kind in endpointByKind.keys.sorted() {
                guard let stats = endpointByKind[kind] else { continue }
                lines.append(
                    "endpoint [\(kind)]: n=\(stats.count), early cuts \(stats.earlyCuts), "
                        + "instant splits \(stats.instantSplits), rest of sentence lost \(stats.lostRemainders), "
                        + "delay p50 \(stats.delayP50Ms) ms, p95 \(stats.delayP95Ms) ms"
                )
            }
            return lines.joined(separator: "\n")
        }
    }

    static func percentile(_ sorted: [Int], _ q: Double) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * q).rounded())))
        return sorted[idx]
    }

    public static func run(
        _ corpus: Corpus,
        usingEarlybird: Bool = true,
        lexicon: VoiceLexicon.Resolved = VoiceLexicon.Resolved(.builtIn, preferredLanguages: ["en-US"])
    ) -> Report {
        func normalized(_ text: String) -> String {
            WakeAndSTTManager.normalizeForTimerComparison(text)
        }

        var missed: [String] = []
        var wrongCommand: [String] = []
        for item in corpus.wakePositives {
            let outcome = replayWake(id: item.id, text: item.text, wakeWord: corpus.wakeWord, lexicon: lexicon)
            if !outcome.woke {
                missed.append(item.id)
            } else if let expected = item.command, normalized(outcome.command) != normalized(expected) {
                wrongCommand.append(item.id)
            }
        }
        let positives = max(1, corpus.wakePositives.count)
        let recall = Double(corpus.wakePositives.count - missed.count) / Double(positives)

        var falseWakes: [String] = []
        for item in corpus.wakeNegatives {
            if replayWake(id: item.id, text: item.text, wakeWord: corpus.wakeWord, lexicon: lexicon).woke {
                falseWakes.append(item.id)
            }
        }

        let dropped = corpus.sideConversation.filter {
            WakeAndSTTManager.shouldDropOpenMicCommand($0, filterEnabled: true, answerWindowOpen: false)
        }.count
        let wronglyDropped = corpus.openMicCommands.filter {
            WakeAndSTTManager.shouldDropOpenMicCommand($0, filterEnabled: true, answerWindowOpen: false)
        }

        var byKind: [String: [EndpointOutcome]] = [:]
        var cutIDs: [String] = []
        var lostIDs: [String] = []
        for utterance in corpus.utterances {
            let outcome = replayEndpoint(utterance, usingEarlybird: usingEarlybird, lexicon: lexicon)
            byKind[outcome.kind, default: []].append(outcome)
            if outcome.cutAfterWord != nil { cutIDs.append(outcome.id) }
            if outcome.remainderKept == false { lostIDs.append(outcome.id) }
        }
        var stats: [String: KindStats] = [:]
        for (kind, outcomes) in byKind {
            let delays = outcomes.map(\.finalDelayMs).sorted()
            stats[kind] = KindStats(
                count: outcomes.count,
                earlyCuts: outcomes.filter { $0.cutAfterWord != nil && !$0.cutPrefixWasInstant }.count,
                instantSplits: outcomes.filter { $0.cutAfterWord != nil && $0.cutPrefixWasInstant }.count,
                lostRemainders: outcomes.filter { $0.remainderKept == false }.count,
                delayP50Ms: percentile(delays, 0.5),
                delayP95Ms: percentile(delays, 0.95)
            )
        }

        return Report(
            wakeRecall: recall,
            missedWakeIDs: missed,
            wrongCommandIDs: wrongCommand,
            falseWakeIDs: falseWakes,
            sideConversationDropped: dropped,
            sideConversationTotal: corpus.sideConversation.count,
            commandsWronglyDropped: wronglyDropped,
            endpointByKind: stats,
            cutUtteranceIDs: cutIDs,
            lostRemainderIDs: lostIDs
        )
    }

    // MARK: - Audio layer (synthesized speech through the bundled recognizer)

    public struct TimedPartial: Equatable, Sendable {
        /// Audio clock in seconds when the recognizer produced this text.
        public let time: Double
        public let text: String

        public init(time: Double, text: String) {
            self.time = time
            self.text = text
        }
    }

    /// When (on the audio clock) a stream of recognizer partials would wake a dormant Benson, or
    /// nil if it never would. Mirrors the live path: direct address wakes at once, a bare
    /// "a benson" wakes only if the transcript then stays unchanged for the bare-wake delay.
    public static func wakeTime(
        partials: [TimedPartial],
        wakeWord: String,
        lexicon: VoiceLexicon.Resolved
    ) -> Double? {
        wakeTrigger(partials: partials, wakeWord: wakeWord, lexicon: lexicon)?.time
    }

    /// The partial that would wake a dormant Benson (its text shows what the recognizer had
    /// heard at that moment, which is often not what the finished transcript says).
    public static func wakeTrigger(
        partials: [TimedPartial],
        wakeWord: String,
        lexicon: VoiceLexicon.Resolved
    ) -> TimedPartial? {
        let bareDelay = Double(max(100, lexicon.wake.ambiguousBareWakeDelayMs)) / 1000.0
        var pendingBare: (text: String, since: Double)?
        for partial in partials {
            if partial.text.isEmpty || WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(partial.text) {
                pendingBare = nil
                continue
            }
            switch WakeAndSTTManager.classifyDormantWake(in: partial.text, wakeWord: wakeWord, lexicon: lexicon) {
            case .direct:
                return partial
            case .ambiguousBare:
                if let pending = pendingBare, pending.text == partial.text {
                    if partial.time - pending.since >= bareDelay { return partial }
                } else {
                    pendingBare = (partial.text, partial.time)
                }
            case .none:
                pendingBare = nil
            }
        }
        return nil
    }

    /// End of speech in seconds: the end of the last 20 ms frame whose level is above the floor.
    public static func speechEndSeconds(in samples: [Float], sampleRate: Int = 16_000) -> Double {
        let frame = max(1, sampleRate / 50)
        guard samples.count >= frame else { return 0 }
        var peak: Float = 0
        for sample in samples { peak = max(peak, abs(sample)) }
        let floor = max(0.004, peak * 0.04)
        var lastActiveEnd = 0
        var start = 0
        while start + frame <= samples.count {
            var sum: Float = 0
            for idx in start..<(start + frame) { sum += samples[idx] * samples[idx] }
            if (sum / Float(frame)).squareRoot() > floor { lastActiveEnd = start + frame }
            start += frame
        }
        return Double(lastActiveEnd) / Double(sampleRate)
    }

    /// Speaks `text` into 16 kHz mono samples with the system `say` tool. Returns nil where
    /// that is not possible (no speech service, sandboxed process, missing voice).
    public static func synthesize(_ text: String, voice: String?, directory: URL) -> [Float]? {
        let sayURL = URL(fileURLWithPath: "/usr/bin/say")
        guard FileManager.default.isExecutableFile(atPath: sayURL.path) else { return nil }
        let output = directory.appendingPathComponent("utterance-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = sayURL
        var arguments: [String] = []
        if let voice, !voice.isEmpty { arguments += ["-v", voice] }
        arguments += ["-o", output.path, "--data-format=LEI16@16000", text]
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        // Never hang a test run on a speech service that does not answer.
        let deadline = Date().addingTimeInterval(20)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0,
              let data = try? Data(contentsOf: output),
              let pcm = pcm16Samples(fromWAV: data),
              pcm.count >= 1_600 else {
            return nil
        }
        let samples = pcm.map { Float($0) / 32_768.0 }
        // A headless machine can hand back a file of silence; that is "no speech", not a result.
        var peak: Float = 0
        for sample in samples { peak = max(peak, abs(sample)) }
        return peak >= 0.01 ? samples : nil
    }

    /// Streams samples through the recognizer in 80 ms steps, as the microphone path does.
    public static func streamPartials(
        model: EarlybirdModel,
        samples: [Float],
        dormantWakeBias: String?
    ) -> [TimedPartial] {
        let stream = model.makeStream(guessWords: 2)
        stream.setDormantWakeBias(phrase: dormantWakeBias)
        var partials: [TimedPartial] = []
        let step = EarlybirdModel.stepSamples
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + step)
            for update in stream.feed(Array(samples[offset..<end])) {
                partials.append(TimedPartial(time: update.time, text: update.text))
            }
            offset = end
        }
        let final = stream.finish()
        partials.append(TimedPartial(time: final.time, text: final.text))
        return partials
    }

    public struct AudioCaseResult: Sendable {
        public let id: String
        public let spoken: String
        public let expectedWake: Bool
        public let heard: String
        public let wakeAtSeconds: Double?
        /// What the recognizer had heard at the moment of the wake.
        public let wakeTriggerText: String?
        /// The utterance starts with the wake phrase (after at most one lead-in word such as "hey" or "um").
        public let opensWithWake: Bool
        /// Every distinct partial, for `--verbose`.
        public let distinctPartials: [String]
        public let speechEndSeconds: Double
        /// How long after the end of speech the transcript's words stopped changing.
        public let settleMs: Int
        public let audioSeconds: Double
        public let computeSeconds: Double

        public var woke: Bool { wakeAtSeconds != nil }
    }

    public struct AudioReport: Sendable {
        public let voice: String
        public let results: [AudioCaseResult]

        public var positives: [AudioCaseResult] { results.filter(\.expectedWake) }
        public var negatives: [AudioCaseResult] { results.filter { !$0.expectedWake } }
        public var wakeRecall: Double {
            positives.isEmpty ? 0 : Double(positives.filter(\.woke).count) / Double(positives.count)
        }
        public var missedWakes: [AudioCaseResult] { positives.filter { !$0.woke } }
        /// Recall where the wake phrase opens the utterance ("Benson, open ...", "hey Benson"), the normal case.
        public var openingWakeRecall: Double {
            let opening = positives.filter(\.opensWithWake)
            return opening.isEmpty ? 0 : Double(opening.filter(\.woke).count) / Double(opening.count)
        }
        /// Recall where other speech comes first ("see you later. Benson, ...").
        public var embeddedWakeRecall: Double {
            let embedded = positives.filter { !$0.opensWithWake }
            return embedded.isEmpty ? 0 : Double(embedded.filter(\.woke).count) / Double(embedded.count)
        }
        public var falseWakes: [AudioCaseResult] { negatives.filter(\.woke) }
        public var settleP50Ms: Int { VoiceRegressionHarness.percentile(results.map(\.settleMs).sorted(), 0.5) }
        public var settleP95Ms: Int { VoiceRegressionHarness.percentile(results.map(\.settleMs).sorted(), 0.95) }
        /// Compute time divided by audio length; below 1 is faster than real time.
        public var realTimeFactor: Double {
            let audio = results.reduce(0) { $0 + $1.audioSeconds }
            return audio > 0 ? results.reduce(0) { $0 + $1.computeSeconds } / audio : 0
        }

        public var summary: String {
            var lines: [String] = []
            lines.append("voice: \(voice), utterances: \(results.count)")
            lines.append(String(
                format: "wake recall (spoken, through the recognizer): %.0f%% (%d of %d)",
                wakeRecall * 100, positives.count - missedWakes.count, positives.count
            ))
            let opening = positives.filter(\.opensWithWake)
            let embedded = positives.filter { !$0.opensWithWake }
            lines.append(String(
                format: "  at the start of the utterance: %.0f%% (%d of %d); after other speech: %.0f%% (%d of %d)",
                openingWakeRecall * 100, opening.filter(\.woke).count, opening.count,
                embeddedWakeRecall * 100, embedded.filter(\.woke).count, embedded.count
            ))
            for miss in missedWakes {
                lines.append("  missed \(miss.id): said \"\(miss.spoken)\", heard \"\(miss.heard)\"")
            }
            lines.append("false wakes on spoken mentions: \(falseWakes.count) of \(negatives.count)")
            for wake in falseWakes {
                lines.append(
                    "  false wake \(wake.id): said \"\(wake.spoken)\", woke on \"\(wake.wakeTriggerText ?? "")\", "
                        + "finished as \"\(wake.heard)\""
                )
            }
            lines.append("words settle after speech ends: p50 \(settleP50Ms) ms, p95 \(settleP95Ms) ms")
            lines.append(String(format: "recognizer speed: %.2fx real time", realTimeFactor))
            return lines.joined(separator: "\n")
        }
    }

    /// Speaks the wake corpus with the system voice and runs it through the recognizer.
    /// Returns nil when speech cannot be synthesized here.
    public static func runAudio(
        _ corpus: Corpus,
        model: EarlybirdModel,
        voice: String = "Samantha",
        limit: Int? = nil,
        lexicon: VoiceLexicon.Resolved = VoiceLexicon.Resolved(.builtIn, preferredLanguages: ["en-US"])
    ) -> AudioReport? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("benson-voice-regression-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: directory) }

        var cases: [(item: Corpus.WakeCase, expected: Bool)] = []
        cases += corpus.wakePositives.filter { $0.speak != false }.prefix(limit ?? Int.max).map { ($0, true) }
        cases += corpus.wakeNegatives.filter { $0.speak != false }.prefix(limit ?? Int.max).map { ($0, false) }

        let bias = WakeAndSTTManager.wakeBiasPhrase(for: corpus.wakeWord, lexicon: lexicon)
        let trailingSilence = [Float](repeating: 0, count: 16_000)
        var results: [AudioCaseResult] = []
        for entry in cases {
            guard let speech = synthesize(entry.item.text, voice: voice, directory: directory) else {
                // No audio for the very first utterance means speech synthesis is not available here.
                if results.isEmpty { return nil }
                continue
            }
            let speechEnd = speechEndSeconds(in: speech)
            let samples = speech + trailingSilence
            let started = CFAbsoluteTimeGetCurrent()
            let partials = streamPartials(model: model, samples: samples, dormantWakeBias: bias)
            let compute = CFAbsoluteTimeGetCurrent() - started
            let finalText = partials.last?.text ?? ""
            // Words only: a full stop added later does not count as the transcript changing.
            let finalWords = WakeAndSTTManager.normalizeForTimerComparison(finalText)
            let settledAt = partials.first(where: {
                WakeAndSTTManager.normalizeForTimerComparison($0.text) == finalWords
            })?.time ?? speechEnd
            let trigger = wakeTrigger(partials: partials, wakeWord: corpus.wakeWord, lexicon: lexicon)
            var distinct: [String] = []
            for partial in partials where partial.text != distinct.last {
                distinct.append(partial.text)
            }
            let leadingWords = entry.item.text.split(whereSeparator: { $0.isWhitespace }).prefix(2).joined(separator: " ")
            let opensWithWake: Bool
            if case .direct = WakeAndSTTManager.classifyDormantWake(in: leadingWords, wakeWord: corpus.wakeWord, lexicon: lexicon) {
                opensWithWake = true
            } else {
                opensWithWake = false
            }
            results.append(AudioCaseResult(
                id: entry.item.id,
                spoken: entry.item.text,
                expectedWake: entry.expected,
                heard: finalText,
                wakeAtSeconds: trigger?.time,
                wakeTriggerText: trigger?.text,
                opensWithWake: opensWithWake,
                distinctPartials: distinct,
                speechEndSeconds: speechEnd,
                settleMs: max(0, Int(((settledAt - speechEnd) * 1000).rounded())),
                audioSeconds: Double(samples.count) / 16_000.0,
                computeSeconds: compute
            ))
        }
        return results.isEmpty ? nil : AudioReport(voice: voice, results: results)
    }

    // MARK: - Command line (`Benson --voice-regression`)

    /// Limits the transcript layer must hold. Measured on the corpus, then pinned: a change
    /// that makes any of these worse fails CI and has to be justified by changing the number.
    public struct Limits: Sendable {
        public var minWakeRecall: Double = 1.0
        public var maxFalseWakes: Int = 0
        public var maxWrongCommands: Int = 0
        public var minSideConversationDropped: Int = 12
        public var maxCommandsWronglyDropped: Int = 0
        /// Kinds where a pause must never end the utterance early.
        public var kindsWithNoEarlyCuts: [String] = ["complete", "deictic", "instant", "thinkingPause"]
        public var maxMidPauseEarlyCuts: Int = 1
        public var maxMidPauseInstantSplits: Int = 2
        public var maxLostRemainders: Int = 0
        public var maxDelayP50Ms: [String: Int] = ["complete": 460, "instant": 300, "deictic": 700]

        public init() {}
    }

    /// Every way `report` is worse than `limits`. Empty means the gate passes.
    public static func violations(of report: Report, limits: Limits = Limits()) -> [String] {
        var problems: [String] = []
        if report.wakeRecall < limits.minWakeRecall {
            problems.append("wake recall fell to \(Int(report.wakeRecall * 100))% (missed \(report.missedWakeIDs))")
        }
        if report.falseWakeIDs.count > limits.maxFalseWakes {
            problems.append("false wakes on mentions: \(report.falseWakeIDs)")
        }
        if report.wrongCommandIDs.count > limits.maxWrongCommands {
            problems.append("command after the wake word captured wrongly: \(report.wrongCommandIDs)")
        }
        if report.sideConversationDropped < limits.minSideConversationDropped {
            problems.append("side conversation dropped only \(report.sideConversationDropped)/\(report.sideConversationTotal)")
        }
        if report.commandsWronglyDropped.count > limits.maxCommandsWronglyDropped {
            problems.append("open-mic commands dropped as chatter: \(report.commandsWronglyDropped)")
        }
        for kind in limits.kindsWithNoEarlyCuts {
            if let stats = report.endpointByKind[kind], stats.earlyCuts + stats.instantSplits > 0 {
                problems.append("\(kind) utterances cut early: \(stats.earlyCuts + stats.instantSplits)")
            }
        }
        if let mid = report.endpointByKind["midPause"] {
            if mid.earlyCuts > limits.maxMidPauseEarlyCuts {
                problems.append("natural mid-sentence pauses cut early: \(mid.earlyCuts) (limit \(limits.maxMidPauseEarlyCuts))")
            }
            if mid.instantSplits > limits.maxMidPauseInstantSplits {
                problems.append("instant commands split from the rest of the sentence: \(mid.instantSplits) (limit \(limits.maxMidPauseInstantSplits))")
            }
        }
        if report.lostRemainderIDs.count > limits.maxLostRemainders {
            problems.append("rest of the sentence thrown away after a cut: \(report.lostRemainderIDs)")
        }
        for (kind, limit) in limits.maxDelayP50Ms.sorted(by: { $0.key < $1.key }) {
            if let stats = report.endpointByKind[kind], stats.delayP50Ms > limit {
                problems.append("\(kind) endpoint delay p50 rose to \(stats.delayP50Ms) ms (limit \(limit) ms)")
            }
        }
        return problems
    }

    /// Runs the harness from the command line and returns the process exit code.
    ///
    ///     Benson --voice-regression [--audio] [--verbose] [--corpus <file>] [--earlybird <dir>]
    ///            [--voice <name>] [--limit <n>] [--min-audio-recall <0..1>] [--max-audio-false-wakes <n>]
    ///
    /// The transcript layer always runs and decides the exit code. `--audio` adds the spoken
    /// layer; it only affects the exit code when one of its two limits is given.
    public static func runCommandLine(arguments: [String]) -> Int32 {
        func value(after flag: String) -> String? {
            guard let idx = arguments.firstIndex(of: flag), idx + 1 < arguments.count else { return nil }
            return arguments[idx + 1]
        }
        let workingDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)

        var corpusCandidates: [URL] = []
        if let explicit = value(after: "--corpus") {
            corpusCandidates.append(URL(fileURLWithPath: explicit))
        }
        corpusCandidates += VoiceLexicon.sharedResourceDirectories().map { $0.appendingPathComponent(corpusFileName) }
        corpusCandidates.append(
            workingDirectory.appendingPathComponent("Resources/Shared", isDirectory: true).appendingPathComponent(corpusFileName)
        )
        var loaded: Corpus?
        for url in corpusCandidates {
            if let data = try? Data(contentsOf: url), let corpus = try? decodeCorpus(data) {
                loaded = corpus
                break
            }
        }
        guard let corpus = loaded else {
            print("voice regression: could not find \(corpusFileName). Pass --corpus <file>.")
            return 2
        }

        let report = run(corpus)
        print("Voice regression, transcript layer")
        print(report.summary)
        let problems = violations(of: report)
        for problem in problems {
            print("REGRESSION: \(problem)")
        }
        var exitCode: Int32 = problems.isEmpty ? 0 : 1

        guard arguments.contains("--audio") else { return exitCode }

        print("")
        print("Voice regression, audio layer")
        var model: EarlybirdModel?
        if let explicit = value(after: "--earlybird") {
            model = try? EarlybirdModel(directory: URL(fileURLWithPath: explicit, isDirectory: true))
        } else if let bundled = try? EarlybirdModel.loadDefault() {
            model = bundled
        } else {
            model = try? EarlybirdModel(directory: workingDirectory.appendingPathComponent("Resources/Earlybird", isDirectory: true))
        }
        guard let model else {
            print("skipped: the bundled recognizer was not found. Pass --earlybird <dir>.")
            return exitCode
        }
        let voice = value(after: "--voice") ?? "Samantha"
        let limit = value(after: "--limit").flatMap { Int($0) }
        guard let audio = runAudio(corpus, model: model, voice: voice, limit: limit) else {
            print("skipped: speech could not be synthesized here (voice \"\(voice)\").")
            return exitCode
        }
        print(audio.summary)
        if arguments.contains("--verbose") {
            for result in audio.results {
                print("\(result.id) [\(result.expectedWake ? "address" : "mention")] \"\(result.spoken)\"")
                for partial in result.distinctPartials where !partial.isEmpty {
                    print("    \(partial)")
                }
            }
        }
        if let minRecall = value(after: "--min-audio-recall").flatMap({ Double($0) }), audio.wakeRecall < minRecall {
            print("REGRESSION: spoken wake recall \(Int(audio.wakeRecall * 100))% is below \(Int(minRecall * 100))%")
            exitCode = 1
        }
        if let maxFalse = value(after: "--max-audio-false-wakes").flatMap({ Int($0) }), audio.falseWakes.count > maxFalse {
            print("REGRESSION: \(audio.falseWakes.count) false wakes on spoken mentions (limit \(maxFalse))")
            exitCode = 1
        }
        return exitCode
    }

    // MARK: - PCM helpers for the optional audio layer

    /// Extracts 16-bit mono PCM samples from a canonical WAV file (as written by `say`).
    public static func pcm16Samples(fromWAV data: Data) -> [Int16]? {
        guard data.count > 44,
              data.prefix(4) == Data("RIFF".utf8),
              data.subdata(in: 8..<12) == Data("WAVE".utf8) else {
            return nil
        }
        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = data.subdata(in: offset..<(offset + 4))
            let size = data.subdata(in: (offset + 4)..<(offset + 8)).withUnsafeBytes { raw -> UInt32 in
                raw.loadUnaligned(as: UInt32.self)
            }
            let bodyStart = offset + 8
            let declared = Int(UInt32(littleEndian: size))
            if chunkID == Data("data".utf8) {
                // `say` writes a placeholder size for streamed output; fall back to the rest of the file.
                let available = data.count - bodyStart
                let length = (declared > 0 && declared <= available) ? declared : available
                let sampleCount = length / 2
                guard sampleCount > 0 else { return nil }
                var samples = [Int16](repeating: 0, count: sampleCount)
                _ = samples.withUnsafeMutableBytes { dst in
                    data.copyBytes(to: dst, from: bodyStart..<(bodyStart + sampleCount * 2))
                }
                return samples.map { Int16(littleEndian: $0) }
            }
            offset = bodyStart + declared + (declared % 2)
        }
        return nil
    }
}
