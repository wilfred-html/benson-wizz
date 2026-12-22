import Foundation

// The words the bar shows while the user speaks a command. They come from the voice pack, the same model that writes
// the final text, run again on the audio so far a few times a second (a pass takes about 50 ms). Earlybird, which
// hears the wake word, is too small to be read: it turned "Go to YouTube" into "Go to your office" on the way.

/// When a preview pass may run. It must never be in the way of the final pass, which starts 150 ms into a pause
/// (`WakeAndSTTManager.finalPassStartSilenceMs`), so none starts once the speaker has stopped.
public enum LivePreviewPolicy {
    /// Time between the starts of two passes, and until the first words show.
    public static let intervalMs = 350
    public static let firstWordsIntervalMs = 200
    /// No pass starts after this much silence: one that is running then is done before the final pass begins.
    public static let maxSilenceMs = 80
    /// The first pass waits for this much speech; less rarely gives a whole word.
    public static let minSpeechMs = 450
    /// Longer audio is heard from a settled word on, so a pass stays short however long the command gets.
    public static let maxWindowSeconds = 10.0
    /// Words this close to the end of a long window are left in it.
    public static let keptTailSeconds = 4.0

    public static func shouldStart(msSinceLastStart: Int, showsWords: Bool, silenceMs: Int, speechMs: Int, isConstrained: Bool) -> Bool {
        !isConstrained && msSinceLastStart >= (showsWords ? intervalMs : firstWordsIntervalMs) && silenceMs <= maxSilenceMs && speechMs >= minSpeechMs
    }
}

/// Turns the passes over one command into what the bar shows: words two passes in a row agreed on, then the rest,
/// which may still change.
public struct LivePreviewText: Sendable {
    public struct Display: Equatable, Sendable {
        public var confirmed: String
        public var uncertain: String

        public static let empty = Display(confirmed: "", uncertain: "")
    }

    /// The bar has room for about this many words; the newest are shown.
    public static let maxWords = 7
    /// A word that reaches this close to the end of the audio is still being said.
    static let cutOffSeconds = 0.16
    /// An unconfirmed word below this confidence is not shown.
    static let minTailConfidence: Float = 0.5

    /// Settled words of a long command, no longer in the window.
    private var settled: [String] = []
    private var previous: [RecognizedWord] = []
    private var confirmedCount = 0

    public init() {}

    static func key(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Adds one pass over the window: its words, with times from the window's start, and the window's length.
    public mutating func add(_ words: [RecognizedWord], windowSeconds: Double) -> Display {
        var agreed = 0
        while agreed < min(words.count, previous.count),
              Self.key(words[agreed].text) == Self.key(previous[agreed].text) {
            agreed += 1
        }
        previous = words
        confirmedCount = agreed
        // The tail: nothing after a word that is still being said or that the model doubts.
        let tail = words[agreed...].prefix { word in
            word.end <= windowSeconds - Self.cutOffSeconds && word.confidence >= Self.minTailConfidence
        }
        return display(confirmed: settled + words[..<agreed].map(\.text), tail: tail.map(\.text))
    }

    /// The final pass heard the whole utterance up to a pause: its words are shown as they are.
    public mutating func settle(_ text: String) -> Display {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        // If the speaker goes on, the next pass agrees with these.
        previous = words.dropFirst(settled.count).map { RecognizedWord(text: $0, start: 0, end: 0, confidence: 1) }
        confirmedCount = 0
        return display(confirmed: words, tail: [])
    }

    /// When the window has grown long, how much of its start can be dropped (seconds), keeping those words as settled.
    public mutating func advance(windowSeconds: Double) -> Double? {
        guard windowSeconds > LivePreviewPolicy.maxWindowSeconds,
              let last = previous[..<confirmedCount].lastIndex(where: { $0.end <= windowSeconds - LivePreviewPolicy.keptTailSeconds }) else {
            return nil
        }
        let cut = previous[last].end
        settled += previous[...last].map(\.text)
        previous = previous[(last + 1)...].map {
            RecognizedWord(text: $0.text, start: $0.start - cut, end: $0.end - cut, confidence: $0.confidence)
        }
        confirmedCount -= last + 1
        return cut
    }

    private func display(confirmed: [String], tail: [String]) -> Display {
        var confirmed = confirmed
        var tail = tail
        // The model ends every clip like a sentence; the speaker has not.
        func unfinished(_ word: String) -> String {
            var word = word
            while let last = word.last, ".,!?;:".contains(last) { word.removeLast() }
            return word
        }
        if let last = tail.last {
            tail[tail.count - 1] = unfinished(last)
        } else if let last = confirmed.last {
            confirmed[confirmed.count - 1] = unfinished(last)
        }
        let extra = confirmed.count + tail.count - Self.maxWords
        if extra > 0 {
            let fromConfirmed = min(extra, confirmed.count)
            confirmed.removeFirst(fromConfirmed)
            tail.removeFirst(extra - fromConfirmed)
        }
        return Display(confirmed: confirmed.joined(separator: " "), uncertain: tail.joined(separator: " "))
    }
}
