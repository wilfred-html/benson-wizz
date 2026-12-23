import Foundation

/// The one place that decides whether something heard may instruct Benson or approve a step (pure, testable).
///
/// The room is ignored unless there is a reason not to: the speaker pressed a button, said Benson's name, or Voice ID
/// recognized the owner and the words ask for something. "Good morning mom" and "I need a fridge" have none of these,
/// whoever says them. Anyone may say stop.
public enum OwnerVoiceGate {
    public enum Speaker: Equatable, Sendable {
        case owner
        case stranger
        /// Voice ID is off, or the clip was too short to tell.
        case unknown

        /// From a Voice ID check. No score means nothing was compared, which proves nobody.
        static func from(_ check: (accepted: Bool, score: Float?)?) -> Speaker {
            guard let check, check.score != nil else { return .unknown }
            return check.accepted ? .owner : .stranger
        }
    }

    public enum Address: Equatable, Sendable {
        /// Push-to-talk or the microphone button.
        case button
        case name
        /// Said into the open microphone with neither.
        case openMic
    }

    public enum Moment: Equatable, Sendable {
        case idle
        /// Benson's own question is on screen.
        case answering
        case working
    }

    public enum Decision: Equatable, Sendable {
        case accept
        case ignore(String)
    }

    public static func decide(
        _ words: String,
        speaker: Speaker,
        address: Address,
        moment: Moment,
        isStop: Bool,
        secondsSinceOwnCommand: Double? = nil,
        lexicon: VoiceLexicon.Resolved = VoiceLexicon.active
    ) -> Decision {
        if isStop || address == .button { return .accept }
        if speaker == .stranger { return .ignore("not your voice") }
        if address == .name { return .accept }
        guard speaker == .owner else { return .ignore("no name, and Voice ID did not confirm it was you") }
        let isForBenson: Bool
        switch moment {
        case .idle:
            isForBenson = OpenMicAddressee.assess(words, lexicon: lexicon) == .addressed
        case .answering:
            isForBenson = ShortAnswerWindow.isShortAnswer(words, lexicon: lexicon)
                || OpenMicAddressee.assess(words, lexicon: lexicon) != .sideChatter
        case .working:
            isForBenson = OpenMicAddressee.allowsSteering(words, secondsSinceOwnCommand: secondsSinceOwnCommand, lexicon: lexicon)
        }
        return isForBenson ? .accept : .ignore("did not sound meant for Benson")
    }

    /// Whether a spoken yes approves the step on the card. Playback and people nearby can say "allow" too.
    public static func approves(speaker: Speaker, saidName: Bool) -> Bool {
        switch speaker {
        case .owner: return true
        case .stranger: return false
        case .unknown: return saidName
        }
    }

    /// Whether speech that resumed right after a command belongs to it. Unless Voice ID knows the voice, only when the
    /// command broke off mid-sentence: whoever talks next in the room does not get to add to it.
    public static func continues(_ command: String, speaker: Speaker) -> Bool {
        switch speaker {
        case .owner: return true
        case .stranger: return false
        case .unknown:
            return WakeAndSTTManager.hasTrailingContinuationWord(command) || VoiceEndpointPolicy.endsOnMidThoughtPause(command)
        }
    }
}
