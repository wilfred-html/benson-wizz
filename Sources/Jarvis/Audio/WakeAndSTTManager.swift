import Accelerate
import AppKit
@preconcurrency import AVFoundation
import Combine
import CoreAudio
import Darwin
import Foundation
import os
@preconcurrency import Speech

private final class AudioConverterOnceFlag: @unchecked Sendable {
    var provided = false
}

/// Power-of-2 lock-free-math 16 kHz mono Int16 circular ring buffer (`262_144` samples = ~16.38s, 512 KB)
/// using bitmask wrap (`& mask`) and contiguous `memcpy` reads/writes (zero `%` modulo, zero per-sample bounds checks).
public struct PowerOfTwoPCMRingBuffer: Sendable {
    public static let defaultCapacity: Int = 262_144 // 2^18 (~16.384s at 16 kHz)

    public let capacity: Int
    public let mask: Int
    private var storage: [Int16]
    public private(set) var totalWritten: Int64 = 0

    public init(capacity: Int = defaultCapacity) {
        // Round up to next power of 2 (minimum 16) so `& mask` is always exact.
        var cap = max(16, capacity)
        if (cap & (cap - 1)) != 0 {
            var p = 16
            while p < cap { p <<= 1 }
            cap = p
        }
        self.capacity = cap
        self.mask = cap - 1
        self.storage = [Int16](repeating: 0, count: cap)
    }

    public mutating func write(_ src: UnsafePointer<Int16>, count: Int) {
        guard count > 0 else { return }
        // If a single write exceeds capacity, keep only the newest `capacity` samples
        let effectiveSrc: UnsafePointer<Int16>
        let effectiveCount: Int
        if count >= capacity {
            effectiveSrc = src.advanced(by: count - capacity)
            effectiveCount = capacity
            totalWritten += Int64(count - capacity)
        } else {
            effectiveSrc = src
            effectiveCount = count
        }

        let startIdx = Int(totalWritten) & mask
        let firstPart = min(effectiveCount, capacity - startIdx)
        let secondPart = effectiveCount - firstPart
        let sampleBytes = MemoryLayout<Int16>.stride

        storage.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            _ = memcpy(dstBase.advanced(by: startIdx), effectiveSrc, firstPart * sampleBytes)
            if secondPart > 0 {
                _ = memcpy(dstBase, effectiveSrc.advanced(by: firstPart), secondPart * sampleBytes)
            }
        }
        totalWritten += Int64(effectiveCount)
    }

    public mutating func write(_ samples: [Int16]) {
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            write(base, count: buf.count)
        }
    }

    public func read(from rawStart: Int64, to rawEnd: Int64, earliestBound: Int64 = 0) -> [Int16] {
        let end = min(rawEnd, totalWritten)
        let earliestAvailable = max(earliestBound, max(0, end - Int64(capacity)))
        let start = max(earliestAvailable, rawStart)
        let count = Int(max(0, end - start))
        guard count > 0 else { return [] }

        let startIdx = Int(start) & mask
        let firstPart = min(count, capacity - startIdx)
        let secondPart = count - firstPart
        let sampleBytes = MemoryLayout<Int16>.stride

        return Array<Int16>(unsafeUninitializedCapacity: count) { outBuf, initializedCount in
            guard let outBase = outBuf.baseAddress else {
                initializedCount = 0
                return
            }
            storage.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress else {
                    initializedCount = 0
                    return
                }
                _ = memcpy(outBase, srcBase.advanced(by: startIdx), firstPart * sampleBytes)
                if secondPart > 0 {
                    _ = memcpy(outBase.advanced(by: firstPart), srcBase, secondPart * sampleBytes)
                }
                initializedCount = count
            }
        }
    }
}

/// What the audio thread reports to the voice loop, off the main actor.
private struct AudioTapCallbacks: Sendable {
    let onLevel: @Sendable (Float) -> Void
    let onAcousticSilence: @Sendable (Int) -> Void
    let onSpeechResumed: @Sendable () -> Void
    let onEarlybirdIdleSilence: @Sendable () -> Void
}

/// Lock-protected, completely nonisolated holder for the active recognition pipeline,
/// anti-aliased `AVAudioConverter` power-of-2 16 kHz mono Int16 ring buffer (~16.4s), and hysteresis RMS acoustic VAD
/// so CoreAudio's realtime tap NEVER touches `@MainActor` or allocates per callback.
private final class AudioRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private let converterOnce = AudioConverterOnceFlag()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var modernFeed: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var earlybirdFeed: (@Sendable ([Int16]) -> Void)?
    private var speechEnhancer: SpeechEnhancerController?
    private var earlybirdGateOpen: Bool = false
    private var earlybirdTrailingLeft: Int = 0
    private var lastEarlybirdFedCursor: Int64 = 0
    private var emittedIdleResetForSilence: Bool = false
    private var isMutedForTTS: Bool = false
    private var isCommandActiveGate: Bool = false
    private var lastMeterUpdate: CFAbsoluteTime = 0
    private var lastEmittedMeterLevel: Float = 0
    private var ambientFloorRMS: Float = 0.0012
    private var hpPrevIn: Float = 0
    private var hpPrevOut: Float = 0
    private var speechActive: Bool = false
    private var lastSpeechAt: CFAbsoluteTime = 0
    private var lastRmsSpeechAt: CFAbsoluteTime = 0
    private var prevSileroVoiceActive: Bool = false
    private var lastResumeNotifyAt: CFAbsoluteTime = 0

    // Persistent anti-aliased converter + pre-allocated scratch buffers (native format -> 16 kHz mono Int16)
    private let pcm16Format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var pcm16Converter: AVAudioConverter?
    private var pcm16Scratch: AVAudioPCMBuffer?
    private var hpFloatScratch: [Float] = [Float](repeating: 0, count: 4096)
    private var hpInt16Scratch: [Int16] = [Int16](repeating: 0, count: 4096)
    private var enhancedFloatScratch: [Float] = []
    private var enhancerGeneration: UInt64 = 0

    // Two 16 kHz mono Int16 rings written in lockstep (same cursors), ~32.8 s each (1 MB):
    // - `pcmRing`: the high-passed (and, while it cancels speaker echo, enhanced) audio that wake detection, voice
    //   activity, Voice ID and the live preview hear.
    // - `recognitionRing`: what the speech engines transcribe: the converter's output with no high-pass and no gain,
    //   as in the owner's dictation recipe. Only while the speech enhancer is actually removing far-end audio does it
    //   hold the enhanced audio instead (echo handling needs it there too).
    private var pcmRing = PowerOfTwoPCMRingBuffer(capacity: AudioRequestBox.ringCapacity)
    private var recognitionRing = PowerOfTwoPCMRingBuffer(capacity: AudioRequestBox.ringCapacity)
    static let ringCapacity = 524_288
    /// Audio kept before the detected speech onset (600 ms, at least the 400 ms that quiet first consonants and a
    /// late Silero onset need).
    static let onsetPreRollSamples: Int64 = 9_600
    private var commandStartCursor: Int64 = 0
    private var lastSpeechOnsetCursor: Int64 = 0
    private var muteEndCursor: Int64 = 0
    private var lastCommittedCursor: Int64 = 0
    private var confirmationStartCursor: Int64 = 0
    /// Recording through a reply's echo tail: the rings keep the microphone, nothing reacts to it.
    private var isRecordingEchoTail: Bool = false
    private var echoTailStartCursor: Int64?
    /// Ring cursor at the end of the last chunk the voice detector called speech.
    private var lastSpeechEndCursor: Int64 = 0

    func configureInputFormat(_ nativeFormat: AVAudioFormat) {
        let conv = AVAudioConverter(from: nativeFormat, to: pcm16Format)
        let scratchCap: AVAudioFrameCount = max(4096, AVAudioFrameCount(ceil(4096.0 * (16_000.0 / max(1.0, nativeFormat.sampleRate)))) + 64)
        let scratch = AVAudioPCMBuffer(pcmFormat: pcm16Format, frameCapacity: scratchCap)
        lock.withLock {
            pcm16Converter = conv
            pcm16Scratch = scratch
            hpPrevIn = 0
            hpPrevOut = 0
            lastEmittedMeterLevel = 0
            ambientFloorRMS = 0.0012
            speechActive = false
            lastSpeechAt = 0
            lastRmsSpeechAt = 0
            prevSileroVoiceActive = false
            lastResumeNotifyAt = 0
            earlybirdGateOpen = false
            earlybirdTrailingLeft = 0
            lastEarlybirdFedCursor = pcmRing.totalWritten
            lastCommittedCursor = pcmRing.totalWritten
            confirmationStartCursor = pcmRing.totalWritten
            enhancerGeneration &+= 1
            emittedIdleResetForSilence = false
        }
    }

    func setCommandActive(_ active: Bool) {
        lock.withLock {
            isCommandActiveGate = active
        }
    }

    func resetVAD() {
        lock.withLock {
            speechActive = false
            lastSpeechAt = 0
            lastRmsSpeechAt = 0
            prevSileroVoiceActive = false
            lastResumeNotifyAt = 0
            lastSpeechOnsetCursor = max(muteEndCursor, lastCommittedCursor)
        }
    }

    func setEarlybirdFeed(_ handler: (@Sendable ([Int16]) -> Void)?) {
        lock.withLock {
            earlybirdFeed = handler
            earlybirdGateOpen = false
            earlybirdTrailingLeft = 0
            lastEarlybirdFedCursor = pcmRing.totalWritten
            lastCommittedCursor = pcmRing.totalWritten
            emittedIdleResetForSilence = false
        }
    }

    func resetEarlybirdGate() {
        lock.withLock {
            earlybirdGateOpen = false
            earlybirdTrailingLeft = 0
            lastEarlybirdFedCursor = pcmRing.totalWritten
            emittedIdleResetForSilence = false
        }
    }

    /// Confirms the dormant gate is still closed and the 1.6s idle-reset latch is still armed
    /// before resetting Earlybird's KV cache. Keeps `emittedIdleResetForSilence = true` and leaves
    /// `lastEarlybirdFedCursor` at the end of the closed trailing window so idle silence triggers
    /// only ONE reset instead of resetting every 20 ms and wiping the 550 ms speech-onset pre-roll.
    func resetEarlybirdGateIfIdle() -> Bool {
        lock.withLock {
            guard !isCommandActiveGate, !earlybirdGateOpen, emittedIdleResetForSilence else {
                return false
            }
            earlybirdTrailingLeft = 0
            return true
        }
    }

    var isMuted: Bool { lock.withLock { isMutedForTTS } }
    /// No command reaches back further than this: the end of the last reply that was spoken.
    var floorCursor: Int64 { lock.withLock { muteEndCursor } }

    func setMuted(_ muted: Bool) {
        lock.withLock {
            isMutedForTTS = muted
            lastEmittedMeterLevel = 0
            enhancerGeneration &+= 1
            speechActive = false
            lastSpeechAt = 0
            lastRmsSpeechAt = 0
            prevSileroVoiceActive = false
            lastResumeNotifyAt = 0
            earlybirdGateOpen = false
            earlybirdTrailingLeft = 0
            let tailStart = echoTailStartCursor
            isRecordingEchoTail = false
            echoTailStartCursor = nil
            if !muted {
                // Post-reply commands never reach back across the mute gap into Benson's own voice. When the echo
                // tail was recorded, the floor is where the reply's audio ended (plus the speaker's output latency),
                // so a command started during the tail keeps its first word ("go to YouTube", not "to YouTube").
                let now = pcmRing.totalWritten
                let floor = WakeAndSTTManager.unmuteFloorCursor(now: now, echoTailStart: tailStart)
                if tailStart == nil {
                    hpPrevIn = 0
                    hpPrevOut = 0
                }
                muteEndCursor = floor
                lastCommittedCursor = floor
                lastSpeechOnsetCursor = floor
                lastEarlybirdFedCursor = now
                confirmationStartCursor = floor
                emittedIdleResetForSilence = false
            }
        }
    }

    /// The reply's audio has ended: until the microphone opens again, keep recording into the rings (nothing
    /// listens to it), so speech that starts during the echo tail is not lost.
    func beginEchoTail() {
        lock.withLock {
            guard isMutedForTTS, !isRecordingEchoTail else { return }
            isRecordingEchoTail = true
            echoTailStartCursor = pcmRing.totalWritten
        }
    }

    /// Stamp the current ring-buffer position after a command finishes/cancels so the next
    /// command's pre-roll never reaches back into prior-command audio (even when TTS replies are off).
    func markCommandCommitted() {
        lock.withLock {
            lastCommittedCursor = max(lastCommittedCursor, pcmRing.totalWritten)
            if lastSpeechOnsetCursor < lastCommittedCursor {
                lastSpeechOnsetCursor = lastCommittedCursor
            }
        }
    }

    /// Unprocessed audio of the current command, from its start (pre-roll included) to now.
    func snapshotRecognitionAudio() -> [Int16] {
        lock.withLock {
            recognitionRing.read(from: commandStartCursor, to: recognitionRing.totalWritten, earliestBound: muteEndCursor)
        }
    }

    /// Unprocessed audio from `startCursor` to now.
    func snapshotRecognitionAudio(from startCursor: Int64) -> [Int16] {
        lock.withLock {
            recognitionRing.read(from: startCursor, to: recognitionRing.totalWritten, earliestBound: muteEndCursor)
        }
    }

    func currentCommandStartCursor() -> Int64 {
        lock.withLock { commandStartCursor }
    }

    /// Ring cursor at the end of the last chunk heard as speech.
    func lastSpeechCursor() -> Int64 {
        lock.withLock { lastSpeechEndCursor }
    }

    /// Starts the command at a known place in the rings.
    func markCommandStart(at cursor: Int64) {
        lock.withLock { commandStartCursor = max(muteEndCursor, lastCommittedCursor, cursor) }
    }

    /// Unprocessed audio of the last `seconds`, no further back than the last command, and where it starts.
    func recentRecognitionAudio(seconds: Double) -> (start: Int64, samples: [Int16]) {
        lock.withLock {
            let end = recognitionRing.totalWritten
            let start = max(muteEndCursor, lastCommittedCursor, end - Int64(seconds * 16_000), 0)
            return (start, recognitionRing.read(from: start, to: end, earliestBound: muteEndCursor))
        }
    }

    /// How much speech the command holds so far, and how long ago the last of it was (ms), by loudness alone: the
    /// neural detector answers a quarter of a second late.
    func commandSpeech(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> (speechMs: Int, silenceMs: Int) {
        lock.withLock {
            guard lastRmsSpeechAt > 0 else { return (0, .max) }
            let start = max(commandStartCursor, lastSpeechOnsetCursor + Self.onsetPreRollSamples)
            let speech = lastSpeechEndCursor > start ? Int((lastSpeechEndCursor - start) / 16) : 0
            return (speech, Int((now - lastRmsSpeechAt) * 1000))
        }
    }

    /// Anchor a fresh Push-to-Talk or manual trigger near the current cursor (keeping a brief
    /// margin so words started a split second before pressing the key aren't clipped).
    func markFreshManualStart(marginSeconds: Double = 0.40) {
        lock.withLock {
            let total = pcmRing.totalWritten
            let margin = Int64(max(0.0, marginSeconds) * 16_000.0)
            let anchor = max(muteEndCursor, max(0, total - margin))
            lastCommittedCursor = max(lastCommittedCursor, anchor)
            lastSpeechOnsetCursor = lastCommittedCursor
        }
    }

    /// How far back a command's audio reaches from the moment it is recognized as one.
    enum CommandStart {
        /// To the start of the speech, or the pre-roll if that is earlier.
        case speechOrPreRoll
        /// Only the pre-roll: something else has been talking since the speech began.
        case preRollOnly
        /// Only to the start of the speech: what came before it is not the user's.
        case speechOnly
    }

    func markCommandStart(preRollSeconds: Double = 1.8, reaching: CommandStart = .speechOrPreRoll) {
        lock.withLock {
            let totalWritten = pcmRing.totalWritten
            let floorCursor = max(muteEndCursor, lastCommittedCursor)
            if reaching == .speechOnly, lastSpeechOnsetCursor >= floorCursor {
                commandStartCursor = lastSpeechOnsetCursor
                return
            }
            let preSamples = Int64(max(1.2, preRollSeconds) * 16_000.0)
            let fallbackStart = max(0, totalWritten - preSamples)
            // Prefer the real acoustic speech-onset cursor if recent (< 10s), taking the EARLIER of onset & word-scaled pre-roll
            // so the first words ("Open YouTube and find the best video...") are NEVER clipped off,
            // while clamping strictly to `floorCursor` so prior commands never bleed in!
            let candidate: Int64
            if reaching != .preRollOnly, lastSpeechOnsetCursor > floorCursor && (totalWritten - lastSpeechOnsetCursor) <= Int64(16_000 * 10) {
                candidate = min(fallbackStart, lastSpeechOnsetCursor)
            } else {
                candidate = fallbackStart
            }
            commandStartCursor = max(floorCursor, candidate)
        }
    }

    private func readRingSliceLocked(from rawStart: Int64, to end: Int64) -> [Int16] {
        pcmRing.read(from: rawStart, to: end, earliestBound: muteEndCursor)
    }

    func snapshotCommandAudio() -> [Int16] {
        lock.withLock {
            readRingSliceLocked(from: commandStartCursor, to: pcmRing.totalWritten)
        }
    }

    func currentWriteCursor() -> Int64 {
        lock.withLock { pcmRing.totalWritten }
    }

    func snapshotAudio(from startCursor: Int64) -> [Int16] {
        lock.withLock {
            readRingSliceLocked(from: startCursor, to: pcmRing.totalWritten)
        }
    }

    func markConfirmationStart() {
        lock.withLock {
            confirmationStartCursor = max(muteEndCursor, max(lastCommittedCursor, pcmRing.totalWritten))
        }
    }

    func snapshotConfirmationAudio(maxSeconds: Double = 4.0) -> [Int16] {
        lock.withLock {
            let total = pcmRing.totalWritten
            let floorCursor = max(muteEndCursor, max(lastCommittedCursor, confirmationStartCursor))
            let maxSamples = Int64(max(0.0, maxSeconds) * 16_000.0)
            let start = max(floorCursor, max(0, total - maxSamples))
            return readRingSliceLocked(from: start, to: total)
        }
    }

    func set(_ newRequest: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock {
            request = newRequest
            speechActive = false
            lastSpeechAt = 0
            lastRmsSpeechAt = 0
            prevSileroVoiceActive = false
            lastResumeNotifyAt = 0
        }
    }

    func setModernFeed(_ handler: (@Sendable (AVAudioPCMBuffer) -> Void)?) {
        lock.withLock {
            modernFeed = handler
        }
    }

    func setSpeechEnhancer(_ enhancer: SpeechEnhancerController?) {
        lock.withLock {
            speechEnhancer = enhancer
        }
    }

    func append(_ buffer: AVAudioPCMBuffer, callbacks: AudioTapCallbacks) {
        append(
            buffer,
            onLevel: callbacks.onLevel,
            onAcousticSilence: callbacks.onAcousticSilence,
            onSpeechResumed: callbacks.onSpeechResumed,
            onEarlybirdIdleSilence: callbacks.onEarlybirdIdleSilence
        )
    }

    private func append(
        _ buffer: AVAudioPCMBuffer,
        onLevel: @escaping @Sendable (Float) -> Void,
        onAcousticSilence: @escaping @Sendable (Int) -> Void,
        onSpeechResumed: @escaping @Sendable () -> Void,
        onEarlybirdIdleSilence: @escaping @Sendable () -> Void
    ) {
        let (req, modern, earlybird, muted, echoTail, enhancer): (
            SFSpeechAudioBufferRecognitionRequest?,
            (@Sendable (AVAudioPCMBuffer) -> Void)?,
            (@Sendable ([Int16]) -> Void)?,
            Bool,
            Bool,
            SpeechEnhancerController?
        ) = lock.withLock {
            (request, modernFeed, earlybirdFeed, isMutedForTTS, isRecordingEchoTail, speechEnhancer)
        }
        if muted && !echoTail { return }
        // When Earlybird is active, skip Apple Speech completely (zero double-STT CPU overhead!)
        if earlybird == nil && !echoTail {
            if let modern {
                modern(buffer)
            } else {
                req?.append(buffer)
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        // The echo tail is only recorded: no enhancer, no voice activity, no Earlybird.
        let useEnhancer = !echoTail && enhancer?.isActiveForAudioPath == true
        var outputs = IngestOutputs(earlybird: earlybird)
        var deferredEnhanceSamples: [Float]?
        var deferredEnhanceRaw: [Int16] = []
        var deferredEnhanceGen: UInt64 = 0

        lock.lock()
        // Convert natively via persistent anti-aliased AVAudioConverter -> 16 kHz mono Int16.
        // Auto-rebuild converter & scratch capacity on the fly if CoreAudio switches hardware format
        // mid-call (e.g. AirPods A2DP 48 kHz -> Bluetooth HFP 8 kHz / 16 kHz mono)!
        var convertedCount = 0
        var sumSq: Float = 0
        if buffer.frameLength > 0 {
            let bufFmt = buffer.format
            if pcm16Converter == nil
                || pcm16Converter?.inputFormat.sampleRate != bufFmt.sampleRate
                || pcm16Converter?.inputFormat.channelCount != bufFmt.channelCount
                || pcm16Converter?.inputFormat.commonFormat != bufFmt.commonFormat
                || pcm16Converter?.inputFormat.isInterleaved != bufFmt.isInterleaved {
                pcm16Converter = AVAudioConverter(from: bufFmt, to: pcm16Format)
                hpPrevIn = 0
                hpPrevOut = 0
                enhancerGeneration &+= 1
            }
            let ratio = 16_000.0 / max(1.0, bufFmt.sampleRate)
            let neededFrames = max(4096, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64)
            if pcm16Scratch == nil || (pcm16Scratch?.frameCapacity ?? 0) < neededFrames {
                pcm16Scratch = AVAudioPCMBuffer(pcmFormat: pcm16Format, frameCapacity: neededFrames)
            }
        }
        if let conv = pcm16Converter, let scratch = pcm16Scratch, buffer.frameLength > 0 {
            scratch.frameLength = scratch.frameCapacity
            let once = converterOnce
            once.provided = false
            var err: NSError?
            let status = conv.convert(to: scratch, error: &err) { _, outStatus in
                if once.provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                once.provided = true
                outStatus.pointee = .haveData
                return buffer
            }
            if status != .error, err == nil, scratch.frameLength > 0, let int16Ptr = scratch.int16ChannelData?[0] {
                let count = Int(scratch.frameLength)
                convertedCount = count
                if hpFloatScratch.count < count {
                    hpFloatScratch = [Float](repeating: 0, count: count)
                    hpInt16Scratch = [Int16](repeating: 0, count: count)
                }
                let n = vDSP_Length(count)
                var invScale: Float = 1.0 / 32768.0
                let hpAlpha: Float = 0.9677
                var prevIn = hpPrevIn
                var prevOut = hpPrevOut

                hpFloatScratch.withUnsafeMutableBufferPointer { fBuf in
                    guard let fPtr = fBuf.baseAddress else { return }
                    vDSP_vflt16(int16Ptr, 1, fPtr, 1, n)
                    vDSP_vsmul(fPtr, 1, &invScale, fPtr, 1, n)

                    // 1-pole 85 Hz causal high-pass filter (0-sample latency): strips DC offset, 50/60 Hz AC hum & fan rumble
                    for i in 0..<count {
                        let rawF = fPtr[i]
                        let hp = hpAlpha * (prevOut + rawF - prevIn)
                        prevIn = rawF
                        prevOut = hp
                        fPtr[i] = hp
                    }

                    if echoTail {
                        recordOnlyLocked(fPtr, raw: int16Ptr, count: count)
                    } else if useEnhancer {
                        deferredEnhanceSamples = Array(UnsafeBufferPointer(start: fPtr, count: count))
                        deferredEnhanceRaw = Array(UnsafeBufferPointer(start: int16Ptr, count: count))
                        deferredEnhanceGen = enhancerGeneration
                    } else {
                        sumSq = feedDownstreamFloat16kLocked(
                            fPtr,
                            count: count,
                            raw: int16Ptr,
                            pendingSileroBatch: &outputs.pendingSileroBatch
                        )
                    }
                }
                hpPrevIn = prevIn
                hpPrevOut = prevOut
            }
        } else if let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            // Defensive fallback if converter wasn't configured
            let n = Int(buffer.frameLength)
            convertedCount = n
            vDSP_svesq(ch, 1, &sumSq, vDSP_Length(n))
        }

        if echoTail {
            lock.unlock()
            return
        }

        if deferredEnhanceSamples == nil, convertedCount > 0 {
            processVADAndEarlybirdLocked(
                convertedCount: convertedCount,
                sumSq: sumSq,
                now: now,
                earlybird: earlybird,
                outputs: &outputs
            )
        }
        lock.unlock()

        if let pendingSamples = deferredEnhanceSamples, let enhancer {
            let gen = deferredEnhanceGen
            let raw = deferredEnhanceRaw
            enhancer.enqueueAndEnhance(pendingSamples) { [weak self] output, wasEnhanced in
                self?.ingestEnhancedFloat16k(
                    output,
                    // Passed through unchanged: recognition keeps the unprocessed samples.
                    raw: (!wasEnhanced && raw.count == output.count) ? raw : nil,
                    generation: gen,
                    onLevel: onLevel,
                    onAcousticSilence: onAcousticSilence,
                    onSpeechResumed: onSpeechResumed,
                    onEarlybirdIdleSilence: onEarlybirdIdleSilence
                )
            }
            return
        }

        emitOutputs(
            outputs,
            onLevel: onLevel,
            onAcousticSilence: onAcousticSilence,
            onSpeechResumed: onSpeechResumed,
            onEarlybirdIdleSilence: onEarlybirdIdleSilence
        )
    }

    private struct IngestOutputs {
        var pendingSileroBatch: SileroVADController.PendingChunkBatch = .empty
        var earlybird: (@Sendable ([Int16]) -> Void)? = nil
        var emitEarlybirdChunk: [Int16]? = nil
        var emitEarlybirdIdleReset: Bool = false
        var emitLevel: Float? = nil
        var emitResumed: Bool = false
        var emitSilenceMs: Int? = nil
        /// A fresh utterance began (voice activity after a pause).
        var emitOnset: Bool = false
    }

    /// Consumes LocalVQE-enhanced 16 kHz mono Float32 samples off the realtime tap thread without double-feeding.
    /// `raw`: the unprocessed samples of the same chunk when the enhancer passed it through unchanged.
    private func ingestEnhancedFloat16k(
        _ samples: [Float],
        raw: [Int16]?,
        generation: UInt64,
        onLevel: @escaping @Sendable (Float) -> Void,
        onAcousticSilence: @escaping @Sendable (Int) -> Void,
        onSpeechResumed: @escaping @Sendable () -> Void,
        onEarlybirdIdleSilence: @escaping @Sendable () -> Void
    ) {
        let count = samples.count
        guard count > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        var outputs = IngestOutputs()

        lock.lock()
        guard !isMutedForTTS, enhancerGeneration == generation else {
            lock.unlock()
            return
        }
        let earlybird = earlybirdFeed
        outputs.earlybird = earlybird
        if enhancedFloatScratch.count < count {
            enhancedFloatScratch = [Float](repeating: 0, count: count)
        }
        if hpInt16Scratch.count < count {
            hpInt16Scratch = [Int16](repeating: 0, count: count)
        }
        var sumSq: Float = 0
        enhancedFloatScratch.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstPtr = dstBuf.baseAddress else { return }
            samples.withUnsafeBufferPointer { srcBuf in
                guard let srcPtr = srcBuf.baseAddress else { return }
                _ = memcpy(dstPtr, srcPtr, count * MemoryLayout<Float>.stride)
            }
            if let raw {
                sumSq = raw.withUnsafeBufferPointer { rawBuf in
                    feedDownstreamFloat16kLocked(dstPtr, count: count, raw: rawBuf.baseAddress, pendingSileroBatch: &outputs.pendingSileroBatch)
                }
            } else {
                sumSq = feedDownstreamFloat16kLocked(dstPtr, count: count, raw: nil, pendingSileroBatch: &outputs.pendingSileroBatch)
            }
        }
        processVADAndEarlybirdLocked(
            convertedCount: count,
            sumSq: sumSq,
            now: now,
            earlybird: earlybird,
            outputs: &outputs
        )
        lock.unlock()

        emitOutputs(
            outputs,
            onLevel: onLevel,
            onAcousticSilence: onAcousticSilence,
            onSpeechResumed: onSpeechResumed,
            onEarlybirdIdleSilence: onEarlybirdIdleSilence
        )
    }

    /// Writes one chunk to both rings. `fPtr` holds the processed samples (high-passed, maybe enhanced) that
    /// detection hears; `raw`, when given, the unprocessed converter output for recognition (else recognition gets
    /// the processed samples too, which happens only while the enhancer is cancelling speaker echo).
    private func feedDownstreamFloat16kLocked(
        _ fPtr: UnsafeMutablePointer<Float>,
        count: Int,
        raw: UnsafePointer<Int16>?,
        pendingSileroBatch: inout SileroVADController.PendingChunkBatch
    ) -> Float {
        let n = vDSP_Length(count)
        var sumSq: Float = 0
        vDSP_svesq(fPtr, 1, &sumSq, n)
        // C1: Copy 16 kHz high-pass-filtered Float32 frames into Silero's fixed ring buffer; yield outside `lock`.
        if SileroVADController.shared.isReadyForAudioTap {
            pendingSileroBatch = SileroVADController.shared.enqueueAudioFloat16k(UnsafeBufferPointer(start: fPtr, count: count))
        }
        if SmartTurnController.shared.isReadyForInference {
            SmartTurnController.shared.pushAudioFloat16k(UnsafeBufferPointer(start: fPtr, count: count))
        }
        writeRingsLocked(fPtr, raw: raw, count: count)
        return sumSq
    }

    /// The echo tail after a reply: kept in both rings for the next command's pre-roll, heard by nothing.
    private func recordOnlyLocked(_ fPtr: UnsafeMutablePointer<Float>, raw: UnsafePointer<Int16>, count: Int) {
        writeRingsLocked(fPtr, raw: raw, count: count)
    }

    private func writeRingsLocked(_ fPtr: UnsafeMutablePointer<Float>, raw: UnsafePointer<Int16>?, count: Int) {
        let n = vDSP_Length(count)
        var scaleUp: Float = 32768.0
        var lo: Float = -32768.0
        var hi: Float = 32767.0
        vDSP_vsmul(fPtr, 1, &scaleUp, fPtr, 1, n)
        vDSP_vclip(fPtr, 1, &lo, &hi, fPtr, 1, n)
        hpInt16Scratch.withUnsafeMutableBufferPointer { iBuf in
            guard let iPtr = iBuf.baseAddress else { return }
            vDSP_vfixr16(fPtr, 1, iPtr, 1, n)
            pcmRing.write(iPtr, count: count)
            recognitionRing.write(raw ?? UnsafePointer(iPtr), count: count)
        }
    }

    private func processVADAndEarlybirdLocked(
        convertedCount: Int,
        sumSq: Float,
        now: CFAbsoluteTime,
        earlybird: (@Sendable ([Int16]) -> Void)?,
        outputs: inout IngestOutputs
    ) {
        let totalWritten = pcmRing.totalWritten
        let rms = sqrt(sumSq / Float(convertedCount))
        // B3: Skip spawning MainActor level-meter tasks completely while popover AND listening meter are inactive!
        let popoverVisible = PopoverMetricsState.isVisibleForAudioTap
        let meterActive = popoverVisible || WakeAndSTTManager.isListeningMeterActiveForAudioTap
        if meterActive && (now - lastMeterUpdate) >= 0.05 {
            lastMeterUpdate = now
            let rawLevel = min(1.0, rms * 10.0)
            let cleanLevel: Float = (!popoverVisible && rawLevel < 0.025) ? 0 : rawLevel
            if popoverVisible || cleanLevel > 0 || lastEmittedMeterLevel > 0 {
                lastEmittedMeterLevel = cleanLevel
                outputs.emitLevel = cleanLevel
            }
        }

        // C1: CoreML Silero neural VAD when loaded & fresh, with graceful automatic fallback
        // to our sensitive dual-threshold hysteresis RMS VAD (strictly capped ambientFloorRMS <= 0.016).
        let thresholds = WakeAndSTTManager.vadThresholds(ambientFloorRMS: ambientFloorRMS)
        let rmsSpeech = speechActive ? (rms > thresholds.hold) : (rms > thresholds.onset)
        if rmsSpeech {
            lastRmsSpeechAt = now
        }
        let silero = SileroVADController.shared.latestSnapshot
        let sileroFresh = silero.isReady && silero.updatedAt > 0 && (now - silero.updatedAt) < 0.75
        let isSpeech: Bool
        if sileroFresh {
            // When Silero's 256 ms chunk latch drops true -> false, backdate `lastSpeechAt` to the
            // most recent RMS-active frame (clamped within 350 ms) to remove 200-350 ms of quantization tail.
            if prevSileroVoiceActive && !silero.isVoiceActive && speechActive && lastRmsSpeechAt > 0 && (now - lastRmsSpeechAt) <= 0.75 {
                let backdated = max(now - 0.35, min(now, lastRmsSpeechAt))
                if backdated < lastSpeechAt {
                    lastSpeechAt = backdated
                }
            }
            prevSileroVoiceActive = silero.isVoiceActive
            if speechActive {
                isSpeech = silero.isVoiceActive || (rms > thresholds.onset * 1.4 && silero.probability >= 0.15)
            } else {
                isSpeech = silero.isVoiceActive || (rms > thresholds.onset * 1.6 && silero.probability >= 0.15)
            }
        } else {
            prevSileroVoiceActive = false
            isSpeech = rmsSpeech
        }

        if isSpeech {
            let silentGap = lastSpeechAt > 0 ? (now - lastSpeechAt) : 10.0
            if !speechActive || silentGap >= 0.85 {
                // Fresh utterance onset: keep 600 ms before it so quiet opening consonants (/h/, /s/, /f/) and a late
                // Silero onset never cost the first word.
                lastSpeechOnsetCursor = max(muteEndCursor, totalWritten - Self.onsetPreRollSamples)
                outputs.emitOnset = true
            }
            if isCommandActiveGate && speechActive && silentGap >= 0.16 && (now - lastResumeNotifyAt) >= 0.15 {
                lastResumeNotifyAt = now
                outputs.emitResumed = true
            }
            speechActive = true
            lastSpeechAt = now
            lastSpeechEndCursor = totalWritten
            emittedIdleResetForSilence = false

            // VAD-gated Earlybird streaming: open gate with 550 ms non-overlapping pre-roll on onset, 0% CPU when quiet!
            if earlybird != nil {
                let chunkStart: Int64
                if !earlybirdGateOpen {
                    earlybirdGateOpen = true
                    earlybirdTrailingLeft = 7_200 // 450 ms trailing audio so 320 ms encoder lookahead + 80 ms step buffer drain cleanly
                    chunkStart = max(lastEarlybirdFedCursor, totalWritten - Int64(convertedCount) - 8_800)
                } else {
                    earlybirdTrailingLeft = 7_200
                    chunkStart = max(lastEarlybirdFedCursor, totalWritten - Int64(convertedCount))
                }
                if totalWritten > chunkStart {
                    outputs.emitEarlybirdChunk = readRingSliceLocked(from: chunkStart, to: totalWritten)
                    lastEarlybirdFedCursor = totalWritten
                }
            }
        } else {
            ambientFloorRMS = WakeAndSTTManager.updatedAmbientFloorRMS(
                current: ambientFloorRMS,
                sampleRMS: rms,
                speechActive: speechActive
            )
            if speechActive {
                let silentFor = now - lastSpeechAt
                if silentFor > 3.0 {
                    // Stop tracking active speech once speaker has been quiet > 3s
                    speechActive = false
                } else if isCommandActiveGate && silentFor >= 0.15 {
                    // B14: Gate silence ticks strictly on `isCommandActive` and fire immediately with zero 55 ms throttle!
                    // From 150 ms, so this Mac's final pass starts before any endpoint can commit.
                    outputs.emitSilenceMs = Int(silentFor * 1000.0)
                }
            }

            // Keep feeding Earlybird continuously while a command is active so a 0.9-1.5s mid-thought pause
            // never drops a gap and splices discontinuous audio into its causal conv layers.
            // When idle, close the gate after 350 ms trailing silence (0% CPU & zero CMVN hallucinations!).
            if earlybird != nil {
                if isCommandActiveGate {
                    let chunkStart = max(lastEarlybirdFedCursor, totalWritten - Int64(convertedCount))
                    if totalWritten > chunkStart {
                        outputs.emitEarlybirdChunk = readRingSliceLocked(from: chunkStart, to: totalWritten)
                        lastEarlybirdFedCursor = totalWritten
                    }
                    earlybirdGateOpen = true
                    earlybirdTrailingLeft = 7_200
                } else if earlybirdGateOpen {
                    if earlybirdTrailingLeft > 0 {
                        let take = min(convertedCount, earlybirdTrailingLeft)
                        let chunkStart = max(lastEarlybirdFedCursor, totalWritten - Int64(convertedCount))
                        let chunkEnd = min(totalWritten, chunkStart + Int64(take))
                        if chunkEnd > chunkStart {
                            outputs.emitEarlybirdChunk = readRingSliceLocked(from: chunkStart, to: chunkEnd)
                            lastEarlybirdFedCursor = chunkEnd
                        }
                        earlybirdTrailingLeft = max(0, earlybirdTrailingLeft - take)
                        if earlybirdTrailingLeft == 0 {
                            earlybirdGateOpen = false
                        }
                    } else {
                        earlybirdGateOpen = false
                    }
                } else if !emittedIdleResetForSilence && lastSpeechAt > 0 && (now - lastSpeechAt) >= 1.6 {
                    emittedIdleResetForSilence = true
                    outputs.emitEarlybirdIdleReset = true
                }
            }
        }
    }

    private func emitOutputs(
        _ outputs: IngestOutputs,
        onLevel: @escaping @Sendable (Float) -> Void,
        onAcousticSilence: @escaping @Sendable (Int) -> Void,
        onSpeechResumed: @escaping @Sendable () -> Void,
        onEarlybirdIdleSilence: @escaping @Sendable () -> Void
    ) {
        if !outputs.pendingSileroBatch.isEmpty {
            outputs.pendingSileroBatch.yield()
        }
        if let eb = outputs.earlybird, let chunk = outputs.emitEarlybirdChunk, !chunk.isEmpty {
            eb(chunk)
        }
        if outputs.emitEarlybirdIdleReset {
            onEarlybirdIdleSilence()
        }
        if let lvl = outputs.emitLevel {
            onLevel(lvl)
        }
        if outputs.emitResumed {
            onSpeechResumed()
        } else if let ms = outputs.emitSilenceMs {
            onAcousticSilence(ms)
        }
        if outputs.emitOnset, let onset = WakeAndSTTManager.voiceOnsetHook.withLock({ $0 }) {
            onset()
        }
    }
}

/// Strictly nonisolated ObjC callback wrappers so Swift 6 NEVER inserts `_swift_task_checkIsolatedSwift`
/// main-actor assertions onto TCC / CoreAudio / Speech framework background callbacks.
private enum AudioCallbackBridge {
    static func requestMicrophoneAccess() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized { return true }
        if status == .denied || status == .restricted { return false }
        return await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                cont.resume(returning: granted)
            }
        }
    }

    static func requestSpeechAccess() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return true }
        if status == .denied || status == .restricted { return false }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { newStatus in
                cont.resume(returning: newStatus == .authorized)
            }
        }
    }

    static func installTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        box: AudioRequestBox,
        callbacks: AudioTapCallbacks
    ) {
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            box.append(buffer, callbacks: callbacks)
        }
    }

    static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onEvent: @escaping @Sendable (String?, Bool, String?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errMsg = error?.localizedDescription
            onEvent(text, isFinal, errMsg)
        }
    }
}

/// Safe, zero-LLM destination detected mid-sentence while the user is still speaking
/// (e.g. "open X and go check my latest post" -> focuses/opens X immediately before speech ends).
public enum SpeculativeTarget: Equatable, Sendable {
    case app(String)
    case url(String, label: String)

    public var displayLabel: String {
        switch self {
        case .app(let name): return name
        case .url(let u, let label): return "\(label) (\(u))"
        }
    }
}

/// Parsed live streaming dictation intent (e.g. "type what's up guys" or "type in the chat what's up guys").
public struct LiveDictationMatch: Equatable, Sendable {
    public let targetBox: String?
    public let body: String

    public init(targetBox: String?, body: String) {
        self.targetBox = targetBox
        self.body = body
    }
}

public enum LiveScrollDirection: Equatable, Sendable {
    case down
    case up
}

public enum LiveScrollMagnitude: Equatable, Sendable {
    case small
    case normal
    case large
    case extreme
}

public struct LiveScrollStep: Equatable, Sendable {
    public let direction: LiveScrollDirection
    public let magnitude: LiveScrollMagnitude

    public init(direction: LiveScrollDirection, magnitude: LiveScrollMagnitude) {
        self.direction = direction
        self.magnitude = magnitude
    }
}

public struct LiveScrollParseResult: Equatable, Sendable {
    public let steps: [LiveScrollStep]
    public let isPureScroll: Bool
    /// What follows the scrolls as something of its own ("scroll down, [go to sleep]"), nil when nothing does or when it
    /// belongs to them ("scroll down to the comments").
    public let rest: String?

    public init(steps: [LiveScrollStep], isPureScroll: Bool, rest: String? = nil) {
        self.steps = steps
        self.isPureScroll = isPureScroll
        self.rest = rest
    }
}

/// Scrolling starts while the words are still coming in, so by the time the whole command is known part of it has
/// happened. This is what is left.
public struct LiveScrollRemainder: Equatable, Sendable {
    /// Scrolls that were asked for and have not run yet.
    public var scrolls: [LiveScrollStep]
    /// The command to carry out, nil when scrolling was all of it.
    public var command: String?
    /// Scrolls in `command` that have run: whoever carries it out must not repeat them.
    public var alreadyScrolled: Int

    /// `done` scrolls have run for `text`, the final transcript. `lastDirection` and `inScrollFlow` are as they were
    /// when it began.
    public static func of(_ text: String, done: Int, lastDirection: LiveScrollDirection?, inScrollFlow: Bool) -> LiveScrollRemainder {
        guard done > 0 else { return .init(scrolls: [], command: text, alreadyScrolled: 0) }
        guard let parsed = WakeAndSTTManager.parseLiveScroll(from: text, lastDirection: lastDirection, inScrollFlow: inScrollFlow) else {
            // "Scroll out" for "scroll up": no more words than the scrolls that ran, and no command. It was heard worse.
            let isSameScroll = text.split(separator: " ").count <= 2 * done && !isInstant(text)
            return .init(scrolls: [], command: isSameScroll ? nil : text, alreadyScrolled: isSameScroll ? 0 : done)
        }
        let missing = Array(parsed.steps.dropFirst(done))
        if parsed.isPureScroll { return .init(scrolls: missing, command: nil, alreadyScrolled: 0) }
        // An instant command behind the scrolls is one on its own too.
        if let rest = parsed.rest, isInstant(rest) { return .init(scrolls: missing, command: rest, alreadyScrolled: 0) }
        return .init(scrolls: missing, command: text, alreadyScrolled: max(done, parsed.steps.count))
    }

    private static func isInstant(_ text: String) -> Bool {
        WakeAndSTTManager.shouldSkipCloudRefine(for: text) || VoiceEndpointPolicy.isCompleteInstantCommand(text)
            || OpenMicMediaPolicy.localCommand(in: text) != nil
    }
}

/// C8: Pure-Swift Smart Dictation post-processor for Push-to-Talk dictation mode:
/// - Strips conversational fillers (`um`, `uh`, `umm`, `er`, `erm`, `hmm`)
/// - Resolves `"scratch that"` resets and inline self-corrections (`"at 2 actually 3pm"` -> `"At 3pm"`, `"Bob I mean Sarah"` -> `"Sarah"`)
/// - Collapses repeated stutter words and normalizes capitalization, spacing, and sentence punctuation.
public enum SmartDictationCleaner {
    private static let standaloneFillers: Set<String> = [
        "um", "umm", "ummm", "uh", "uhh", "uhhh", "er", "erm", "hmm", "hmmm", "ah"
    ]
    private static let meridiemAndUnits: Set<String> = [
        "am", "pm", "a.m.", "p.m.", "o'clock", "oclock", "thirty", "fifteen", "forty", "fifty",
        "percent", "dollars", "bucks", "minutes", "mins", "hours", "hrs", "seconds", "days", "weeks", "months"
    ]
    private static let contractionFixes: [String: String] = [
        "i": "I", "i'm": "I'm", "i'll": "I'll", "i've": "I've", "i'd": "I'd"
    ]
    private static let questionStarters: Set<String> = [
        "what", "where", "when", "who", "why", "how", "is", "are", "was", "were",
        "do", "does", "did", "can", "could", "would", "will", "should"
    ]

    public static func clean(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // 1. Handle "scratch that" (sentence/clause-aware)
        text = resolveScratchThat(text)
        guard !text.isEmpty else { return "" }

        // 2. Tokenize on whitespace and resolve inline self-corrections ("actually", "no wait", "wait no", "I mean", "or rather")
        let rawTokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var resolved: [String] = []
        resolved.reserveCapacity(rawTokens.count)

        func norm(_ token: String) -> String {
            token.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
        }

        func backtrackForCorrection(nextToken: String?, isClausePivot: Bool = false, remainingReplacementCount: Int = 1) {
            guard !resolved.isEmpty else { return }
            let nextNorm = nextToken.map(norm) ?? ""

            // Find the start of the current sentence so clause backtracking never deletes a prior completed sentence.
            var sentenceStart = 0
            for idx in stride(from: resolved.count - 1, through: 0, by: -1) {
                if let lastCh = resolved[idx].last, ".!?".contains(lastCh) {
                    sentenceStart = idx + 1
                    break
                }
            }
            let avail = resolved.count - sentenceStart
            guard avail > 0 else { return }

            // 1. If replacement repeats an anchor word in the current sentence (up to 8–10 tokens back,
            //    e.g. "let's meet at the coffee shop on Tuesday no I meant at the office on Wednesday"),
            //    drop back to that anchor word so the entire erroneous multi-word phrase is replaced!
            if !nextNorm.isEmpty {
                let maxLookback = min(isClausePivot ? 10 : 8, avail)
                for offset in 1...maxLookback {
                    let idx = resolved.count - offset
                    if norm(resolved[idx]) == nextNorm {
                        resolved.removeSubrange(idx..<resolved.count)
                        return
                    }
                }
            }

            // 2. For explicit clause-reset pivots ("no I meant", "wait make that", "actually make that", "no no")
            //    followed by a multi-word replacement (>= 3 words), roll back to the nearest clause boundary
            //    (comma/semicolon or leading clause preposition) rather than only dropping 1 word!
            if isClausePivot && remainingReplacementCount >= 3 {
                let clauseLeadWords: Set<String> = [
                    "to", "at", "for", "on", "in", "about", "that", "with", "from", "by", "let's", "lets"
                ]
                var clauseCut = sentenceStart
                let scanLimit = max(sentenceStart, resolved.count - 10)
                for idx in stride(from: resolved.count - 1, through: scanLimit, by: -1) {
                    if let lastCh = resolved[idx].last, ",;:".contains(lastCh) {
                        clauseCut = idx + 1
                        break
                    }
                    if idx > sentenceStart && clauseLeadWords.contains(norm(resolved[idx])) && (resolved.count - idx) >= 2 {
                        clauseCut = idx + 1
                        break
                    }
                }
                if clauseCut < resolved.count {
                    resolved.removeSubrange(clauseCut..<resolved.count)
                    return
                }
            }

            // 3. If previous two tokens form a quantity+unit pair (e.g. "2 pm", "ten thirty"), drop both
            if avail >= 2 {
                let lastNorm = norm(resolved[resolved.count - 1])
                let prevNorm = norm(resolved[resolved.count - 2])
                let prevLooksNumeric = prevNorm.first?.isNumber == true || [
                    "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "next", "this", "last"
                ].contains(prevNorm)
                if meridiemAndUnits.contains(lastNorm) && prevLooksNumeric {
                    resolved.removeLast(2)
                    return
                }
            }

            // 4. For explicit clause pivots with a 2-word replacement (e.g. "email Bob Smith no I meant Sarah Chen")
            //    where the trailing 2 tokens are both capitalized proper names, drop both!
            if isClausePivot && remainingReplacementCount == 2 && avail >= 2 {
                let lastTok = resolved[resolved.count - 1]
                let prevTok = resolved[resolved.count - 2]
                if lastTok.first?.isUppercase == true && prevTok.first?.isUppercase == true {
                    resolved.removeLast(2)
                    return
                }
            }

            resolved.removeLast()
        }

        var i = 0
        while i < rawTokens.count {
            let curNorm = norm(rawTokens[i])
            let nextNorm = (i + 1 < rawTokens.count) ? norm(rawTokens[i + 1]) : ""
            let next2Norm = (i + 2 < rawTokens.count) ? norm(rawTokens[i + 2]) : ""

            // Strip standalone fillers first (keeping them from blocking correction anchors)
            if standaloneFillers.contains(curNorm) {
                i += 1
                continue
            }

            // Three-word clause self-correction pivots ("no I meant", "wait I meant", "sorry I meant",
            // "actually I meant", "no make that", "wait make that", "actually make that", "no I mean")
            if i + 3 < rawTokens.count && !resolved.isEmpty {
                let isThreeWordClausePivot =
                    ((curNorm == "no" || curNorm == "wait" || curNorm == "sorry" || curNorm == "actually")
                        && nextNorm == "i" && (next2Norm == "meant" || next2Norm == "mean")) ||
                    ((curNorm == "no" || curNorm == "wait" || curNorm == "actually")
                        && nextNorm == "make" && next2Norm == "that") ||
                    (curNorm == "never" && nextNorm == "mind" && next2Norm == "actually")
                if isThreeWordClausePivot {
                    var look = i + 3
                    while look < rawTokens.count && standaloneFillers.contains(norm(rawTokens[look])) {
                        look += 1
                    }
                    let remCount = max(0, rawTokens.count - look)
                    backtrackForCorrection(
                        nextToken: look < rawTokens.count ? rawTokens[look] : nil,
                        isClausePivot: true,
                        remainingReplacementCount: remCount
                    )
                    i = look
                    continue
                }
            }

            // Two-word self-correction pivots
            if i + 2 < rawTokens.count && !resolved.isEmpty {
                let isTwoWordPivot =
                    (curNorm == "no" && nextNorm == "wait") ||
                    (curNorm == "wait" && nextNorm == "no") ||
                    (curNorm == "i" && (nextNorm == "mean" || nextNorm == "meant")) ||
                    (curNorm == "or" && nextNorm == "rather") ||
                    (curNorm == "make" && nextNorm == "that") ||
                    (curNorm == "no" && nextNorm == "no")
                if isTwoWordPivot {
                    var look = i + 2
                    while look < rawTokens.count && standaloneFillers.contains(norm(rawTokens[look])) {
                        look += 1
                    }
                    let isClause = (curNorm == "make" && nextNorm == "that") || (curNorm == "no" && nextNorm == "no")
                        || (curNorm == "i" && nextNorm == "meant")
                    backtrackForCorrection(
                        nextToken: look < rawTokens.count ? rawTokens[look] : nil,
                        isClausePivot: isClause,
                        remainingReplacementCount: max(0, rawTokens.count - look)
                    )
                    i = look
                    continue
                }
            }

            // Single-word self-correction pivot ("actually" mid-sentence with a replacement token following)
            if curNorm == "actually" && !resolved.isEmpty && i + 1 < rawTokens.count {
                var look = i + 1
                while look < rawTokens.count && standaloneFillers.contains(norm(rawTokens[look])) {
                    look += 1
                }
                if look < rawTokens.count {
                    backtrackForCorrection(
                        nextToken: rawTokens[look],
                        isClausePivot: false,
                        remainingReplacementCount: max(0, rawTokens.count - look)
                    )
                    i = look
                    continue
                }
            }

            // Collapse immediate repeated stutter words ("the the" -> "the")
            if let last = resolved.last, !curNorm.isEmpty, norm(last) == curNorm {
                i += 1
                continue
            }

            // Strip leading stray comma/punctuation left behind by stripped fillers
            var token = rawTokens[i]
            if resolved.isEmpty {
                token = token.trimmingCharacters(in: CharacterSet(charactersIn: ",;:"))
            }
            if !token.isEmpty {
                resolved.append(token)
            }
            i += 1
        }

        guard !resolved.isEmpty else { return "" }

        // 3. Normalize standalone English "I" contractions & clean punctuation spacing
        let normalizedTokens: [String] = resolved.map { tok in
            let core = tok.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",.!?;:"))
            if let fixed = contractionFixes[core] {
                var leading = ""
                var trailing = ""
                for ch in tok {
                    if ",.!?;:".contains(ch) { leading.append(ch) } else { break }
                }
                for ch in tok.reversed() {
                    if ",.!?;:".contains(ch) { trailing.insert(ch, at: trailing.startIndex) } else { break }
                }
                return leading + fixed + trailing
            }
            return tok
        }

        var joined = normalizedTokens.joined(separator: " ")
        for punct in [",", ".", "!", "?", ";", ":"] {
            joined = joined.replacingOccurrences(of: " \(punct)", with: punct)
        }
        joined = joined.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
        guard !joined.isEmpty else { return "" }

        // 4. Capitalize start of string and start of each sentence
        var chars = Array(joined)
        var capNext = true
        for idx in chars.indices {
            let ch = chars[idx]
            if capNext && ch.isLetter {
                let upper = String(ch).uppercased()
                if let first = upper.first {
                    chars[idx] = first
                }
                capNext = false
            } else if ch == "." || ch == "!" || ch == "?" {
                capNext = true
            } else if !ch.isWhitespace && ch != "\"" && ch != "'" && ch != "(" {
                capNext = false
            }
        }
        var out = String(chars).trimmingCharacters(in: .whitespacesAndNewlines)

        // 5. Add clean terminal punctuation on full sentences (>= 4 words) without mangling short fragments ("At 3pm")
        let wordList = out.split(whereSeparator: { $0.isWhitespace })
        if wordList.count >= 4, let lastChar = out.last, !".!?;:".contains(lastChar) {
            let firstWord = wordList.first.map { $0.lowercased().filter { $0.isLetter } } ?? ""
            if questionStarters.contains(firstWord) {
                out.append("?")
            } else {
                out.append(".")
            }
        }
        return out
    }

    private struct DictationRegex: @unchecked Sendable {
        let regex: NSRegularExpression
    }

    private static let scratchThatRegex: DictationRegex? = (try? NSRegularExpression(
        pattern: #"\b(?:(?:actually|wait|no)\s+)?scratch\s+that\b[,.!?]*"#,
        options: [.caseInsensitive]
    )).map(DictationRegex.init)

    private static func resolveScratchThat(_ input: String) -> String {
        guard let regex = scratchThatRegex?.regex else {
            return input
        }
        var current = input
        while let match = regex.firstMatch(in: current, range: NSRange(location: 0, length: (current as NSString).length)) {
            let ns = current as NSString
            let before = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
            let after = ns.substring(from: match.range.location + match.range.length)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
            // Keep any completed prior sentence before the scratched clause
            var preservedPrefix = ""
            if let lastTermIdx = before.lastIndex(where: { $0 == "." || $0 == "!" || $0 == "?" }) {
                preservedPrefix = String(before[...lastTermIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if preservedPrefix.isEmpty {
                current = after
            } else if after.isEmpty {
                current = preservedPrefix
            } else {
                current = preservedPrefix + " " + after
            }
        }
        return current.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Minimal-RAM (<45 MB) Apple Speech + local Acoustic VAD wake-word & command listener:
/// - Adaptive RMS+ZCR VAD + `endAudio()` flush (~280–380 ms EOS-to-text instead of 1–2s!)
/// - Live streaming dictation ("type in the chat what's up guys" types words live AS you speak, $0)
/// - Skydive-style speculative mid-speech pre-launch & 200 ms early draft dispatch (cancels cleanly if you keep talking)
/// - Ignores pure punctuation/casing edits so timers never falsely reset
/// - Fires `onCommandReady` BEFORE deferring STT session restart (shaves 20–40 ms off critical path)
@MainActor
public final class WakeAndSTTManager {
    public static let shared = WakeAndSTTManager()

    public var onCommandReady: ((String, Bool) -> Void)?
    public var onSteeringNote: ((String, Bool) -> Void)?
    public var onSpeculativeTarget: ((SpeculativeTarget) -> Void)?
    public var onSpeculativeDraftReady: ((String, Bool) -> Void)?
    public var onSpeculativeDraftCancelled: (() -> Void)?
    public var onSpeechOnset: (() -> Void)?
    public var onPerceptionWarmup: ((String) -> Void)?
    public var onLiveDictationStart: ((String?) -> Bool)?
    public var onLiveDictationDelta: ((String) -> Void)?
    public var onLiveDictationEnd: (() -> Void)?
    public var onLiveScroll: ((LiveScrollStep) -> Void)?
    public var onEmergencyStop: (() -> Void)?
    public var onQuickUndo: (() -> Void)?
    public var onSleepListening: (() -> Void)?
    public var onConfirmationDecision: ((Bool) -> Void)?
    public var onSmartDictationReady: ((String) -> Void)?
    /// Optional ~20 Hz voice-level callback active ONLY while `setListeningMeterActive(true)` (0% idle cost).
    public var onListeningVoiceLevel: (@MainActor (Float) -> Void)?

    private nonisolated static let listeningMeterActiveLock = OSAllocatedUnfairLock(initialState: false)

    /// Thread-safe ~4 ns check for whether the listening voice-level meter should emit 20 Hz RMS updates.
    public nonisolated static var isListeningMeterActiveForAudioTap: Bool {
        listeningMeterActiveLock.withLock { $0 }
    }

    /// Enables or disables 20 Hz RMS voice-level emissions to `onListeningVoiceLevel` (0% idle cost when off).
    public func setListeningMeterActive(_ active: Bool) {
        Self.listeningMeterActiveLock.withLock { $0 = active }
        if !active {
            onListeningVoiceLevel?(0)
        }
    }

    /// Canonical 24 kHz mono Float32 format for the shared AEC-referenced TTS playback node.
    public nonisolated static let ttsPlaybackFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!

    private let audioEngine = AVAudioEngine()
    private let ttsPlayerNode = AVAudioPlayerNode()
    private var ttsGraphConnected = false
    private let requestBox = AudioRequestBox()
    private var stateCancellables: Set<AnyCancellable> = []
    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    /// Type-erased holder for `#available(macOS 26.0, *) ModernSpeechEngine` so Jarvis builds cleanly on macOS 14+ target.
    private var modernEngineBox: AnyObject?
    private var usingModernAnalyzer: Bool = false
    private var usingEarlybird: Bool = false
    private var latestEarlybirdUpdate: EarlybirdUpdate?
    private var activeInputFormat: AVAudioFormat?
    private var configObserver: NSObjectProtocol?
    private var routeChangeTask: Task<Void, Never>?

    public private(set) var isRunning = false
    private var preferOnDevice = true
    private var onDeviceCooldownUntil: Date = .distantPast
    private var consecutiveOnDeviceErrors = 0
    private var lastLoggedError = ""
    private var sessionGeneration: Int = 0
    private var isCommandActive = false {
        didSet {
            requestBox.setCommandActive(isCommandActive)
            EarlybirdLocalSTT.shared.setCommandActive(isCommandActive)
            syncEarlybirdGuessGate()
            syncDormantWakeBias()
            if voiceProcessingEnabled {
                updateVoiceProcessingDucking(active: isCommandActive || isTTSBargeInActive)
            }
        }
    }
    private var isCommittingCommand = false {
        didSet { syncDormantWakeBias() }
    }
    private var activeCloudRefineID: UUID = UUID()
    private var isSteeringCapture = false {
        didSet { syncEarlybirdGuessGate() }
    }
    private var capturedViaWakeWord = false
    private var capturedViaManualTrigger = false
    private var capturedViaPushToTalk = false
    private var pttModeAtCapture: PushToTalkMode = .command
    private var isTTSBargeInActive = false
    private var voiceProcessingEnabled = false
    private var pendingDisableVoiceProcessing = false
    private var deferNextBargeInReset = false
    private var isReconfiguringForAEC = false
    private var lastEmergencyStopAt: CFAbsoluteTime = 0
    private var hasFiredSpeculativeTarget = false {
        didSet { syncEarlybirdGuessGate() }
    }
    private var hasFiredSpeculativeDraft = false
    private var hasFiredPerceptionWarmup = false
    private var hasSentEndAudioFlush = false
    private var baselineTextBeforeCapture = ""
    private var latestCommandText = ""
    private var lastNormalizedCommand = ""
    private var lastCommandChangedAt: CFAbsoluteTime = 0

    // Live streaming dictation state ("type what's up guys" / "type in the chat ...")
    private var isLiveDictating = false {
        didSet { syncEarlybirdGuessGate() }
    }

    private func syncEarlybirdGuessGate() {
        let enabled = isCommandActive && !isSteeringCapture && !isLiveDictating && !hasFiredSpeculativeTarget
        EarlybirdLocalSTT.shared.setGuessEnabled(enabled)
    }

    private func syncDormantWakeBias(isSessionAwake: Bool? = nil, wakeWord: String? = nil) {
        let state = AppState.shared
        let awake = isSessionAwake ?? state.isSessionAwake
        let word = wakeWord ?? state.wakeWord
        // While something plays, an open mic needs the wake word as much as a sleeping one.
        let isDormant = isRunning && (!awake || state.isOpenMicHeldForMedia)
            && (!isCommandActive || isCaptureHeldForMedia) && !isCommittingCommand
        EarlybirdLocalSTT.shared.setDormantWakeBias(phrase: isDormant ? Self.wakeBiasPhrase(for: word) : nil)
    }
    private var liveDictationDeclined = false
    private var liveDictatedWords: [String] = []
    private var liveDictationPrefixTyped = false

    // Instant 0ms live-partial scrolling & 10-second Scroll Flow ("scroll down ... more ... more ... up")
    private var liveScrolledStepCount = 0
    private var isLiveScrollingPure = false
    /// The scroll flow as this utterance began: its own scrolls change it.
    private var scrollFlowAtCapture: (direction: LiveScrollDirection?, isOn: Bool) = (nil, false)
    /// The scrolls that ran while the command now being transcribed was spoken.
    private var committedLiveScroll: (done: Int, direction: LiveScrollDirection?, isOn: Bool) = (0, nil, false)
    private var lastLiveScrollDirection: LiveScrollDirection?
    private var lastLiveScrollAt: CFAbsoluteTime = 0

    private var isInScrollFlow: Bool {
        lastLiveScrollDirection != nil && (CFAbsoluteTimeGetCurrent() - lastLiveScrollAt) < 10.0
    }

    private var silenceTimer: Task<Void, Never>?
    private var cloudRefineTask: Task<Void, Never>?
    private var steeringRefineTask: Task<Void, Never>?
    private var confirmationVerifyTask: Task<Void, Never>?
    private var recycleTimer: Task<Void, Never>?
    private var restartTimer: Task<Void, Never>?
    private var idleSleepTimer: Task<Void, Never>?
    private var smartTurnTask: Task<Void, Never>?
    private var isEnrollingSpeaker = false
    private var smartTurnStartedAt: CFAbsoluteTime = 0
    private var smartTurnPauseToken: Int = 0
    private var smartTurnEvaluatedToken: Int = -1
    private var smartTurnLastProb: Float?
    private var confirmationArmedAt: Date = .distantPast
    private var lastProcessedTranscriptLength = 0
    /// Length of the last transcript seen, and where the speech of the current voice hold begins in it.
    private var lastTranscriptLength = 0
    private var voiceHoldTranscriptStart: Int?
    /// The latest fresh utterance that may start a voice hold: when it began (uptime) and where its words begin
    /// in the transcript. It starts the hold only once the recognizer writes a word (`startVoiceHoldIfWordsHeard`).
    private var pendingVoiceOnset: (uptime: Double, transcriptStart: Int)?
    /// When the last command or steering note was committed (uptime). Speech right after it is its tail.
    private var lastCommitUptime: Double = 0
    /// When the voice detector last heard a fresh utterance begin (uptime).
    private var lastVoiceOnsetUptime: Double?
    /// Where the words of the current utterance begin in the transcript (its length when the speech began).
    private var utteranceTextStart = 0
    /// When the speech of the current capture began (uptime).
    private var captureSpeechStart: Double = 0
    /// The current transcript holds words heard while something played; they are never part of a command.
    private var transcriptHasHeldWords = false
    /// Already said in the activity log that speech is being ignored, for what is playing now.
    private var hasLoggedHeldSpeech = false
    /// When Benson last pressed pause (uptime), and when speech was heard to begin since.
    private var ownPauseUptime: Double?
    private var onsetsSinceOwnPause: [Double] = []
    /// The words in the bar (`startLivePreview`).
    private var previewTask: Task<Void, Never>?
    private var previewText = LivePreviewText()
    /// The last short utterance while something played that was no command (its words, normalized): not looked at again.
    private var decidedHeldWords = ""
    /// Earlybird heard the wake word of this capture while something played: until the voice pack hears it too, nothing
    /// happens on the words.
    private var wakeWordNeedsProof = false
    /// Where in the rings Earlybird had just heard it.
    private var wakeHeardCursor: Int64 = 0
    /// The voice pack listening for the wake word over what plays (`watchHeldSpeechForWakeWord`).
    private var heldWakeTask: Task<Void, Never>?

    /// Called off the audio thread when a fresh utterance begins.
    nonisolated static let voiceOnsetHook = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    /// A fresh utterance began. By itself it holds nothing: noise, a cough, the room or the end of the command's
    /// own last word open the voice detector too, so the hold waits for the recognizer's first word. Never for
    /// Benson's own voice (the microphone is muted while it speaks) or its chimes. While something plays, the words
    /// must name Benson (`startVoiceHoldIfWordsHeard`).
    func handleVoiceOnset() {
        let now = ProcessInfo.processInfo.systemUptime
        lastVoiceOnsetUptime = now
        utteranceTextStart = lastTranscriptLength
        decidedHeldWords = ""
        if ownPauseUptime != nil { onsetsSinceOwnPause.append(now) }
        guard !JarvisOrchestrator.shared.isVoiceHoldActive else { return }
        guard !isEnrollingSpeaker,
              !DarianTTSPlayer.shared.isSpeaking,
              now > SoundCuePlayer.shared.playingUntilUptime + 0.3 else {
            pendingVoiceOnset = nil
            return
        }
        pendingVoiceOnset = (ProcessInfo.processInfo.systemUptime, lastTranscriptLength)
    }

    /// While a task runs, the first real word of fresh speech starts the voice hold (`VoiceHoldPolicy.shouldStartHold`):
    /// new actions wait until it is clear whether the words are for Benson. The hold hears everything said since
    /// the speech began.
    private func startVoiceHoldIfWordsHeard(lower: String) {
        guard let onset = pendingVoiceOnset else { return }
        let state = AppState.shared
        guard JarvisOrchestrator.shared.hasRunningTask,
              state.phase != .confirming,
              !isEnrollingSpeaker,
              !DarianTTSPlayer.shared.isSpeaking else { return }
        var start = onset.transcriptStart
        if lower.count < start {
            // The recognizer began a new transcript since the onset.
            start = 0
            pendingVoiceOnset = (onset.uptime, 0)
        }
        let from = lower.index(lower.startIndex, offsetBy: min(start, lower.count))
        let heard = String(lower[from...])
        let onsetMsAfterCommit: Int? = lastCommitUptime > 0
            ? Int(((onset.uptime - lastCommitUptime) * 1000).rounded())
            : nil
        let continues = speechContinuesLastCommand(onsetUptime: onset.uptime)
        guard VoiceHoldPolicy.shouldStartHold(
            heard: heard,
            onsetMsAfterCommit: onsetMsAfterCommit,
            wakeWord: state.wakeWord,
            wakeWordRequired: !state.isSessionAwake || isSpeechHeldForMedia(),
            continuesCommand: continues
        ) else { return }
        pendingVoiceOnset = nil
        voiceHoldTranscriptStart = start
        JarvisOrchestrator.shared.beginVoiceHold(continuingCommand: continues)
        if JarvisOrchestrator.shared.isVoiceHoldActive {
            JarvisOrchestrator.shared.updateVoiceHold(utterance: heard)
        }
    }
    /// Short 16 kHz mono WAV clip of the latest open-session command for optional Gemini Decision 2 audio-tonality triage.
    private var lastCommittedWAVData: Data?

    /// This Mac's final pass, started at the first pause on the whole utterance so far (the voice pack, wake word
    /// cut out of the audio). It runs during the end-of-speech wait and is reused at commit when no speech resumed,
    /// so always hearing the whole utterance again adds little time. Its text also seeds the speculative draft.
    private struct FinalPass {
        let id: Int
        let sessionGen: Int
        /// Ring cursor where the command window starts.
        let windowStart: Int64
        /// Window samples the pass covered.
        let windowSamples: Int
        /// The last speech the voice detector had heard when the pass began.
        let lastSpeechCursor: Int64
        let task: Task<LocalCommandPass, Never>
        /// What it heard, once it is done.
        var text: String?
    }
    private var finalPass: FinalPass?
    private var finalPassCounter: Int = 0
    /// Where the wake word ended in the current window (found by the first pass of the utterance).
    private var utteranceWakeCut: (windowStart: Int64, samples: Int)?
    /// Speech that resumes this soon after a command was committed, while nothing irreversible has run for it, is
    /// joined to it and the whole thing transcribed again (`commitContinuation`).
    nonisolated static let continuationMergeWindowSeconds: Double = 1.5
    /// The command committed last, while it may still take a continuation.
    private struct CommittedCommand {
        /// The text the orchestrator was given.
        let text: String
        /// The task it started.
        let taskID: UUID
        let committedUptime: Double
        let windowStart: Int64
        let viaWakeWord: Bool
        let fromOpenSession: Bool
        /// Scrolls that ran while it was spoken.
        var liveScrolls = 0
    }
    private var lastCommittedCommand: CommittedCommand?
    /// Set just before a command is handed over, so `dispatchFinalText` can remember the task it started.
    private var pendingCommitWindow: (windowStart: Int64, viaWakeWord: Bool, fromOpenSession: Bool)?
    /// The current capture began within the merge window of `lastCommittedCommand`.
    private var captureContinuesLastCommand = false
    /// Deferred bare wake ("a benson" with nothing after it): the transcript being watched and its timer.
    private var pendingBareWakeText: String?
    private var pendingBareWakeTask: Task<Void, Never>?
    /// Silence already elapsed when the VAD last reported it (feeds the stage timings at commit).
    private var lastAcousticSilenceMs: Int = 0
    /// Set once per mic-failure episode so the user is told once, not on every retry.
    private var hasReportedMicFailure = false
    /// When Benson itself last rebuilt the audio graph (voice processing on or off).
    private var lastSelfReconfigureAt: CFAbsoluteTime = 0
    /// True once the capture engine has been pinned to a non-default input device.
    private var hasPinnedInputDevice = false

    // Control words (stop, confirm, deny, sleep, filler, continuation) and the wake and endpoint
    // constants live in `Resources/Shared/voice-lexicon.json`, loaded through `VoiceLexicon.active`
    // so the macOS and Windows apps share one copy.
    private nonisolated static var stopWords: Set<String> { VoiceLexicon.active.stopWords }
    /// Distinct confirmation phrases (excludes casual "yes" / "do it" so background speech/videos can't easily trigger).
    private nonisolated static var confirmWords: Set<String> { VoiceLexicon.active.confirmWords }

    /// Sentence-final words that mean the speaker paused mid-thought ("and", "of", "the", "um", and
    /// dangling modifiers like "find the best..."). Pronouns ("this", "that") and verbs ("open",
    /// "play") are deliberately absent: "what is this" and "explain that" are complete commands.
    private nonisolated static var trailingContinuationWords: Set<String> { VoiceLexicon.active.continuationWords }

    /// Known UI text-input target nouns for live streaming dictation ("type in the chat ...").
    private nonisolated static let liveDictationBoxNouns: Set<String> = [
        "chat", "chat box", "chatbox", "search", "search bar", "search box",
        "message", "message box", "comment", "comment box", "reply", "reply box",
        "input", "text box", "textbox", "box", "field", "composer", "bar",
        "address bar", "url bar", "subject", "note", "notes", "prompt"
    ]

    private init() {
        Self.voiceOnsetHook.withLock {
            $0 = { Task { @MainActor in WakeAndSTTManager.shared.handleVoiceOnset() } }
        }
    }

    public func requestPermissions(includeSpeech: Bool? = nil) async -> (mic: Bool, speech: Bool) {
        let state = AppState.shared
        let mic = await AudioCallbackBridge.requestMicrophoneAccess()
        let canUseEarlybirdOnly = EarlybirdLocalSTT.isAvailableOnDisk()
            && state.sttMode.usesEarlybirdTriggerWhenAvailable
        // Commands in a language the voice pack does not cover need Apple's speech recognition.
        let shouldRequestSpeech = includeSpeech ?? (!canUseEarlybirdOnly || !SpeechLanguagePlan.current.usesVoicePack)
        let speech: Bool
        if shouldRequestSpeech {
            speech = await AudioCallbackBridge.requestSpeechAccess()
        } else {
            speech = SFSpeechRecognizer.authorizationStatus() == .authorized
        }
        state.permissions.microphone = mic
        state.permissions.speechRecognition = speech
        if mic && (speech || canUseEarlybirdOnly) && state.isWakeListeningEnabled && !isRunning {
            startListening()
        }
        return (mic, speech)
    }

    public func requestSpeechPermission() async -> Bool {
        let speech = await AudioCallbackBridge.requestSpeechAccess()
        let state = AppState.shared
        state.permissions.speechRecognition = speech
        if speech && state.permissions.microphone && state.isWakeListeningEnabled && !isRunning {
            startListening()
        }
        return speech
    }

    private static func contextualStrings(for wakeWord: String) -> [String] {
        let base = wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        var list: [String] = []
        if !base.isEmpty {
            let cap = base.prefix(1).uppercased() + base.dropFirst()
            list.append(cap)
            if base.lowercased() != cap.lowercased() {
                list.append(base)
            }
            for v in wakeWordVariants(for: base).prefix(4) where !list.contains(where: { $0.caseInsensitiveCompare(v) == .orderedSame }) {
                list.append(v.prefix(1).uppercased() + v.dropFirst())
            }
        }
        let defaults = [
            "Benson", "Brave", "WhatsApp", "Chrome", "Safari",
            "Slack", "Notion", "Figma", "Terminal", "VS Code", "OpenAI", "Anthropic",
            "confirm", "cancel", "abort", "new session", "clear drawings", "type in the chat"
        ]
        for item in defaults where !list.contains(where: { $0.caseInsensitiveCompare(item) == .orderedSame }) {
            list.append(item)
        }
        return list
    }

    /// Upper ceiling on `ambientFloorRMS` so call/speaker bleed can NEVER ratchet VAD onset out of reach.
    public nonisolated static let maxAmbientFloorRMS: Float = 0.016

    public nonisolated static func vadThresholds(ambientFloorRMS: Float) -> (onset: Float, hold: Float) {
        let clamped = min(maxAmbientFloorRMS, max(0.0006, ambientFloorRMS))
        let onset = min(0.034, max(0.0028, clamped * 2.1))
        let hold = min(0.022, max(0.0015, clamped * 1.35))
        return (onset, hold)
    }

    public nonisolated static func updatedAmbientFloorRMS(
        current: Float,
        sampleRMS: Float,
        speechActive: Bool
    ) -> Float {
        let clampedCurrent = min(maxAmbientFloorRMS, max(0.0006, current))
        let (onset, _) = vadThresholds(ambientFloorRMS: clampedCurrent)
        if sampleRMS < onset * 0.85 {
            let alpha: Float = sampleRMS < clampedCurrent ? 0.14 : 0.008
            return min(maxAmbientFloorRMS, max(0.0006, clampedCurrent * (1.0 - alpha) + sampleRMS * alpha))
        }
        if !speechActive && sampleRMS <= maxAmbientFloorRMS * 2.0 {
            let alpha: Float = 0.004
            let target = min(sampleRMS, maxAmbientFloorRMS)
            return min(maxAmbientFloorRMS, max(0.0006, clampedCurrent * (1.0 - alpha) + target * alpha))
        }
        return clampedCurrent
    }

    /// Pins the capture engine to the microphone chosen in Settings, or, with the input on automatic,
    /// to the built-in mic while the macOS default input is a Bluetooth headset (so AirPods keep their
    /// full-quality audio). Otherwise the engine follows the macOS default input.
    private func applyPreferredInputDevice() {
        let state = AppState.shared
        let resolution = AudioInputDevices.resolveLive(preferredUID: state.preferredInputDeviceUID)
        let targetID: AudioDeviceID
        let targetUID: String?
        let targetName: String
        switch resolution {
        case .followSystemDefault:
            guard hasPinnedInputDevice, let defaultID = AudioInputDevices.defaultInputDeviceID() else {
                AudioInputDevices.activeOverrideUID = nil
                return
            }
            // Previously pinned: hand the engine back to the system default.
            targetID = defaultID
            targetUID = nil
            targetName = "system default"
        case .use(let device):
            targetID = device.deviceID
            targetUID = device.uid
            targetName = device.name
        }
        guard let unit = audioEngine.inputNode.audioUnit else { return }
        var deviceID = targetID
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status == noErr {
            let changed = AudioInputDevices.activeOverrideUID != targetUID
            hasPinnedInputDevice = (targetUID != nil)
            AudioInputDevices.activeOverrideUID = targetUID
            if changed {
                AppState.shared.appendLog("Microphone: \(targetName)")
            }
        } else {
            if !voiceProcessingEnabled {
                AudioInputDevices.activeOverrideUID = nil
            }
            AppState.shared.appendLog("Could not switch microphone to \(targetName) (error \(status)); \(voiceProcessingEnabled ? "keeping current input while echo cancellation is active" : "using the system default")")
        }
    }

    /// Restarts capture so a changed microphone preference takes effect.
    public func applyInputDevicePreferenceChange() {
        guard isRunning else { return }
        stopListening()
        if AppState.shared.isWakeListeningEnabled {
            startListening()
        }
    }

    /// Tells the user once per episode that the microphone could not start, instead of only logging it.
    private func reportMicFailure(_ detail: String) {
        AppState.shared.micFailureNote = detail
        guard !hasReportedMicFailure else { return }
        hasReportedMicFailure = true
        AppState.shared.recordError("Benson can't hear you. \(detail)")
        SoundCuePlayer.shared.play(.error)
        AppState.shared.showReply(
            "Benson can't hear you. \(detail)",
            autoHideAfter: 10.0,
            speak: false,
            actionLabel: "Retry"
        ) {
            WakeAndSTTManager.shared.retryMicrophone()
        }
    }

    private func clearMicFailure() {
        hasReportedMicFailure = false
        if AppState.shared.micFailureNote != nil {
            AppState.shared.micFailureNote = nil
        }
    }

    /// Tears the capture graph down and starts it again (the "Retry" action after a mic failure).
    public func retryMicrophone() {
        hasReportedMicFailure = false
        stopListening()
        if AppState.shared.isWakeListeningEnabled {
            startListening()
        }
    }

    /// A configuration-change notification that arrives just after Benson's own voice-processing
    /// toggle is the echo of that toggle, not a real route change. The engine has already been
    /// rebuilt and restarted by then, so rebuilding it again would cut the spoken reply mid-sentence.
    nonisolated static let selfReconfigureDebounceSeconds: Double = 1.5

    nonisolated static func shouldIgnoreConfigurationChange(
        now: CFAbsoluteTime,
        lastSelfReconfigureAt: CFAbsoluteTime,
        engineRunning: Bool,
        isReconfiguring: Bool
    ) -> Bool {
        if isReconfiguring { return true }
        guard engineRunning, lastSelfReconfigureAt > 0 else { return false }
        return (now - lastSelfReconfigureAt) < selfReconfigureDebounceSeconds
    }

    /// What the audio thread reports back: the meter level, silence and resumed speech of a command, idle silence.
    private static func makeTapCallbacks() -> AudioTapCallbacks {
        AudioTapCallbacks(
            onLevel: { level in
                Task { @MainActor in
                    if PopoverMetricsState.shared.isVisible {
                        AppState.shared.micLevel = level
                    }
                    if WakeAndSTTManager.isListeningMeterActiveForAudioTap {
                        WakeAndSTTManager.shared.onListeningVoiceLevel?(level)
                    }
                }
            },
            onAcousticSilence: { silenceMs in
                Task { @MainActor in
                    WakeAndSTTManager.shared.handleAcousticSilence(silenceMs: silenceMs)
                }
            },
            onSpeechResumed: {
                Task { @MainActor in
                    WakeAndSTTManager.shared.handleSpeechResumed()
                }
            },
            onEarlybirdIdleSilence: {
                Task { @MainActor in
                    WakeAndSTTManager.shared.handleEarlybirdIdleSilence()
                }
            }
        )
    }

    // MARK: - Speech from files (tests)

    /// Starts the voice loop with no microphone and no audio engine: tests feed it recorded audio through
    /// `makeFileAudioSink`, at the pace of the clock, through the same path as the microphone tap.
    func startWithoutMicrophone(format: AVAudioFormat) async -> Bool {
        guard !isRunning else { return false }
        isRunning = true
        requestBox.configureInputFormat(format)
        let ok = await EarlybirdLocalSTT.shared.startStreaming { [weak self] update in
            guard let self, self.isRunning, self.usingEarlybird else { return }
            self.handleEarlybirdUpdate(update)
        }
        guard ok else {
            isRunning = false
            return false
        }
        usingEarlybird = true
        requestBox.setEarlybirdFeed(EarlybirdLocalSTT.shared.makeAudioFeedHandler())
        observeSession()
        syncDormantWakeBias()
        return true
    }

    /// Takes file audio one microphone buffer at a time, off the main actor, as the tap does.
    func makeFileAudioSink() -> @Sendable (AVAudioPCMBuffer) -> Void {
        let box = requestBox
        let callbacks = Self.makeTapCallbacks()
        return { buffer in box.append(buffer, callbacks: callbacks) }
    }

    var isOutputSpeechMuted: Bool { requestBox.isMuted }
    var earliestUsableAudioCursor: Int64 { requestBox.floorCursor }

    /// Forgets everything heard so far, between two test clips.
    func resetBetweenFiles() {
        cancelPendingCloudSTT()
        cancelPendingCaptureForExternalCommand()
        lastCommittedCommand = nil
        beginRecognitionSession()
    }

    private func installAudioEngineTapAndStart() -> AVAudioFormat? {
        if !audioEngine.isRunning {
            audioEngine.reset()
        }
        applyPreferredInputDevice()
        if voiceProcessingEnabled {
            updateVoiceProcessingDucking(active: isCommandActive || isTTSBargeInActive)
        }
        let inputNode = audioEngine.inputNode
        var format = inputNode.outputFormat(forBus: 0)
        if format.sampleRate <= 0 || format.channelCount == 0 {
            format = inputNode.inputFormat(forBus: 0)
        }
        guard format.sampleRate > 0, format.channelCount > 0 else {
            return nil
        }

        activeInputFormat = format
        requestBox.configureInputFormat(format)
        requestBox.setSpeechEnhancer(SpeechEnhancerController.shared)

        AudioCallbackBridge.installTap(
            on: inputNode,
            format: format,
            box: requestBox,
            callbacks: Self.makeTapCallbacks()
        )

        do {
            audioEngine.prepare()
            try audioEngine.start()
            clearMicFailure()
            return format
        } catch {
            inputNode.removeTap(onBus: 0)
            AppState.shared.appendLog("AudioEngine start error: \(error.localizedDescription)")
            return nil
        }
    }

    /// Cleanly rebuilds the CoreAudio tap + AVAudioConverter on route / format changes (e.g. AirPods joining a
    /// FaceTime/Zoom/Discord call and switching 48 kHz A2DP -> 8 kHz / 16 kHz HFP) with debounced retries so
    /// Jarvis NEVER goes permanently deaf mid-call!
    private func handleAudioConfigurationChange() {
        guard AppState.shared.isWakeListeningEnabled else { return }
        // The notification is delivered asynchronously, after the voice-processing toggle that
        // caused it has finished, so a boolean "reconfiguring" flag is already false by then.
        // A timestamp recognises it as our own echo.
        if Self.shouldIgnoreConfigurationChange(
            now: CFAbsoluteTimeGetCurrent(),
            lastSelfReconfigureAt: lastSelfReconfigureAt,
            engineRunning: audioEngine.isRunning,
            isReconfiguring: isReconfiguringForAEC
        ) {
            return
        }
        SpeechEnhancerController.shared.resetDelayAndState()
        routeChangeTask?.cancel()
        routeChangeTask = Task { @MainActor [weak self] in
            let retryDelaysMs: [UInt64] = [250, 450, 800, 1200, 1800]
            var deferredForReply = false
            for (attempt, delayMs) in retryDelaysMs.enumerated() {
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
                guard !Task.isCancelled, let self, AppState.shared.isWakeListeningEnabled else { return }

                // Never reset the engine while the shared playback node is mid-reply and capture is
                // still healthy: that would stop the reply and rebuild the mic tap as the user answers.
                if self.audioEngine.isRunning,
                   self.ttsPlayerNode.engine === self.audioEngine,
                   self.ttsPlayerNode.isPlaying {
                    deferredForReply = true
                    continue
                }
                // Nothing actually changed: the engine is running on the same input format.
                if self.audioEngine.isRunning, let active = self.activeInputFormat {
                    let current = self.audioEngine.inputNode.outputFormat(forBus: 0)
                    if current.sampleRate == active.sampleRate && current.channelCount == active.channelCount {
                        return
                    }
                }
                deferredForReply = false

                // Rebuild audio graph & converter cleanly without unloading Earlybird weights from RAM
                self.audioEngine.inputNode.removeTap(onBus: 0)
                self.audioEngine.stop()
                self.audioEngine.reset()
                if self.voiceProcessingEnabled {
                    if Self.isOutputHeadphonesOrBluetooth() || (!self.isTTSBargeInActive && !self.isCommandActive) {
                        self.detachSharedTTSPlayerIfNeeded()
                        if self.audioEngine.inputNode.isVoiceProcessingEnabled {
                            try? self.audioEngine.inputNode.setVoiceProcessingEnabled(false)
                        }
                        if self.audioEngine.outputNode.isVoiceProcessingEnabled {
                            try? self.audioEngine.outputNode.setVoiceProcessingEnabled(false)
                        }
                        self.voiceProcessingEnabled = false
                        self.pendingDisableVoiceProcessing = false
                    } else if self.ttsGraphConnected {
                        self.attachSharedTTSPlayerIfNeeded()
                        self.updateVoiceProcessingDucking(active: self.isCommandActive || self.isTTSBargeInActive)
                    }
                }

                if let newFormat = self.installAudioEngineTapAndStart() {
                    self.isRunning = true
                    SpeechEnhancerController.shared.resetDelayAndState()
                    AppState.shared.appendLog("Audio route rebuilt (\(Int(newFormat.sampleRate))Hz, \(newFormat.channelCount)ch)")
                    self.rewireActiveSpeechBackend(for: newFormat)
                    return
                }
                if attempt == 0 {
                    AppState.shared.appendLog("Audio route settling; retrying mic tap...")
                }
            }
            guard let self else { return }
            if deferredForReply {
                // The reply was still playing through every attempt: look again once it has had time to end.
                self.routeChangeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.routeChangeTask = nil
                    self.handleAudioConfigurationChange()
                }
                return
            }
            self.isRunning = false
            AppState.shared.appendLog("Audio route change recovery failed; waiting for next audio change")
            self.reportMicFailure("The microphone could not start. Another app may be holding it, or no input device is connected.")
        }
    }

    public func startListening() {
        guard !isRunning, !AppState.shared.isPrivacyPaused else { return }
        isRunning = true

        observeSession()
        MediaPlaybackMonitor.shared.setActive(AppState.shared.isSessionAwake)
        syncDormantWakeBias()

        if configObserver == nil {
            configObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: audioEngine,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleAudioConfigurationChange()
                }
            }
        }

        guard let format = installAudioEngineTapAndStart() else {
            isRunning = false
            LiveCaptionState.shared.clear()
            AppState.shared.appendLog("No valid microphone input format — retrying on audio route settle")
            handleAudioConfigurationChange()
            return
        }

        if AppState.shared.sttMode.usesEarlybirdTriggerWhenAvailable && EarlybirdLocalSTT.isAvailableOnDisk() {
            startEarlybirdBackend(fallbackFormat: format)
        } else {
            startAppleSpeechBackend(format: format)
        }
    }

    private func startEarlybirdBackend(fallbackFormat: AVAudioFormat) {
        Task { @MainActor [weak self] in
            guard let self, self.isRunning, AppState.shared.sttMode.usesEarlybirdTriggerWhenAvailable else { return }
            let ok = await EarlybirdLocalSTT.shared.startStreaming { [weak self] update in
                guard let self, self.isRunning, self.usingEarlybird else { return }
                self.handleEarlybirdUpdate(update)
            }
            guard self.isRunning, AppState.shared.sttMode.usesEarlybirdTriggerWhenAvailable else {
                if ok { EarlybirdLocalSTT.shared.unloadFromMemory() }
                return
            }
            if ok {
                self.usingEarlybird = true
                self.latestEarlybirdUpdate = nil
                self.requestBox.setEarlybirdFeed(EarlybirdLocalSTT.shared.makeAudioFeedHandler())
                self.syncDormantWakeBias()
                let packNote = ParakeetLocalSTT.isModelDownloaded()
                    ? "; \(ParakeetLocalSTT.activeChoice.shortName) hears every command and writes the live words"
                    : ""
                AppState.shared.appendLog("Speech engine: Earlybird-29M for the wake word\(packNote)")
            } else {
                self.usingEarlybird = false
                self.requestBox.setEarlybirdFeed(nil)
                AppState.shared.appendLog("Earlybird unavailable — falling back to Apple Speech")
                self.startAppleSpeechBackend(format: fallbackFormat)
            }
        }
    }

    private func rewireActiveSpeechBackend(for format: AVAudioFormat) {
        if usingEarlybird {
            requestBox.setEarlybirdFeed(EarlybirdLocalSTT.shared.makeAudioFeedHandler())
        } else if usingModernAnalyzer {
            stopAppleSpeechBackend()
            startAppleSpeechBackend(format: format)
        } else if recognizer != nil {
            beginRecognitionSession()
        } else if AppState.shared.sttMode.usesEarlybirdTriggerWhenAvailable && EarlybirdLocalSTT.isAvailableOnDisk() {
            startEarlybirdBackend(fallbackFormat: format)
        } else {
            startAppleSpeechBackend(format: format)
        }
    }

    private func startAppleSpeechBackend(format: AVAudioFormat) {
        if #available(macOS 26.0, *) {
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.usingEarlybird else { return }
                let engine = ModernSpeechEngine()
                self.modernEngineBox = engine
                self.requestBox.setModernFeed(engine.makeAudioFeedHandler())
                let ok = await engine.start(
                    nativeFormat: format,
                    contextualStrings: Self.contextualStrings(for: AppState.shared.wakeWord),
                    onTranscript: { [weak self] text, isFinal in
                        guard let self, self.isRunning, self.usingModernAnalyzer, !self.usingEarlybird, self.modernEngineBox === engine else { return }
                        self.handleTranscript(text, isFinal: isFinal)
                    },
                    onError: { [weak self] errMsg in
                        guard let self, self.isRunning, self.usingModernAnalyzer, !self.usingEarlybird, self.modernEngineBox === engine else { return }
                        AppState.shared.appendLog("SpeechAnalyzer notice: \(errMsg) - falling back to legacy Apple Speech")
                        self.usingModernAnalyzer = false
                        self.modernEngineBox = nil
                        self.requestBox.setModernFeed(nil)
                        self.startLegacySpeechFallback(sampleRate: format.sampleRate)
                    }
                )
                guard self.isRunning, !self.usingEarlybird, self.modernEngineBox === engine else {
                    await engine.stop()
                    return
                }
                if ok {
                    self.usingModernAnalyzer = true
                    AppState.shared.appendLog("Speech engine: macOS 26 SpeechAnalyzer (on-device, \(Int(format.sampleRate))Hz + local VAD)")
                } else {
                    self.usingModernAnalyzer = false
                    self.modernEngineBox = nil
                    self.requestBox.setModernFeed(nil)
                    self.startLegacySpeechFallback(sampleRate: format.sampleRate)
                }
            }
        } else {
            startLegacySpeechFallback(sampleRate: format.sampleRate)
        }
    }

    private func stopAppleSpeechBackend() {
        usingModernAnalyzer = false
        recycleTimer?.cancel()
        recycleTimer = nil
        restartTimer?.cancel()
        restartTimer = nil
        requestBox.setModernFeed(nil)
        if #available(macOS 26.0, *), let engine = modernEngineBox as? ModernSpeechEngine {
            modernEngineBox = nil
            Task { @MainActor in
                await engine.stop()
            }
        } else {
            modernEngineBox = nil
        }
        recognitionTask?.cancel()
        recognitionTask = nil
        requestBox.set(nil)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
    }

    private func startLegacySpeechFallback(sampleRate: Double) {
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), rec.isAvailable else {
            AppState.shared.appendLog("SpeechRecognizer unavailable for en-US")
            return
        }
        self.recognizer = rec
        beginRecognitionSession()
        AppState.shared.appendLog("Wake listener active (\"\(AppState.shared.wakeWord)\", \(Int(sampleRate))Hz + local VAD)")
    }

    public func stopListening() {
        routeChangeTask?.cancel()
        routeChangeTask = nil
        isRunning = false
        MediaPlaybackMonitor.shared.setActive(false)
        heldWakeTask?.cancel()
        stopLivePreview()
        usingModernAnalyzer = false
        usingEarlybird = false
        latestEarlybirdUpdate = nil
        activeInputFormat = nil
        sessionGeneration += 1
        silenceTimer?.cancel()
        silenceTimer = nil
        cloudRefineTask?.cancel()
        cloudRefineTask = nil
        steeringRefineTask?.cancel()
        steeringRefineTask = nil
        confirmationVerifyTask?.cancel()
        confirmationVerifyTask = nil
        activeCloudRefineID = UUID()
        isCommittingCommand = false
        recycleTimer?.cancel()
        recycleTimer = nil
        restartTimer?.cancel()
        restartTimer = nil
        idleSleepTimer?.cancel()
        idleSleepTimer = nil
        resetSmartTurnPauseState(clearAudio: true)
        isCommandActive = false
        isSteeringCapture = false
        capturedViaWakeWord = false
        capturedViaManualTrigger = false
        capturedViaPushToTalk = false
        isTTSBargeInActive = false
        pendingDisableVoiceProcessing = false
        deferNextBargeInReset = false
        syncDormantWakeBias()
        hasFiredSpeculativeTarget = false
        hasFiredSpeculativeDraft = false
        hasFiredPerceptionWarmup = false
        hasSentEndAudioFlush = false
        isLiveDictating = false
        liveDictationDeclined = false
        liveDictatedWords = []
        liveDictationPrefixTyped = false
        liveScrolledStepCount = 0
        isLiveScrollingPure = false
        lastLiveScrollDirection = nil
        lastLiveScrollAt = 0
        latestCommandText = ""
        lastNormalizedCommand = ""
        baselineTextBeforeCapture = ""
        lastProcessedTranscriptLength = 0
        lastCommittedWAVData = nil
        invalidateFinalPass()
        cancelPendingBareWake()
        lastAcousticSilenceMs = 0
        requestBox.resetVAD()
        requestBox.setEarlybirdFeed(nil)
        EarlybirdLocalSTT.shared.unloadFromMemory()
        requestBox.setModernFeed(nil)
        if #available(macOS 26.0, *), let engine = modernEngineBox as? ModernSpeechEngine {
            modernEngineBox = nil
            Task { @MainActor in
                await engine.stop()
            }
        } else {
            modernEngineBox = nil
        }
        recognitionTask?.cancel()
        recognitionTask = nil
        requestBox.set(nil)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        if voiceProcessingEnabled || ttsGraphConnected {
            isReconfiguringForAEC = true
            lastSelfReconfigureAt = CFAbsoluteTimeGetCurrent()
            detachSharedTTSPlayerIfNeeded()
            if audioEngine.inputNode.isVoiceProcessingEnabled {
                try? audioEngine.inputNode.setVoiceProcessingEnabled(false)
            }
            if audioEngine.outputNode.isVoiceProcessingEnabled {
                try? audioEngine.outputNode.setVoiceProcessingEnabled(false)
            }
            voiceProcessingEnabled = false
            isReconfiguringForAEC = false
        }
        audioEngine.reset()
        AppState.shared.micLevel = 0
        if Self.isListeningMeterActiveForAudioTap {
            onListeningVoiceLevel?(0)
        }
        if AppState.shared.phase == .listening {
            AppState.shared.phase = .sleeping
        }
    }

    /// A spoken reply's audio has ended and the microphone opens again after the echo tail: record the tail (nothing
    /// listens to it) so the next command's pre-roll can reach back to the reply's end.
    public func beginOutputSpeechEchoTail() {
        requestBox.beginEchoTail()
    }

    /// After a spoken reply, the first samples of the echo tail are skipped: the speaker's own output latency (50 ms).
    nonisolated static let echoTailGuardSamples: Int64 = 800

    /// Where the audio Benson may use begins after a reply: where its echo tail began (plus the output-latency
    /// guard), or now when no tail was recorded.
    nonisolated static func unmuteFloorCursor(now: Int64, echoTailStart: Int64?) -> Int64 {
        guard let echoTailStart else { return now }
        return min(now, echoTailStart + echoTailGuardSamples)
    }

    /// Temporarily gate microphone capture while Darian TTS plays a spoken reply so Jarvis never hears itself.
    public func setOutputSpeechMuted(_ muted: Bool) {
        // Hiding a reply that is not being spoken "unmutes" too, on every wake word. The audio before it must stay: it
        // holds the wake word, and the start of the command when the name was recognized late.
        guard muted || requestBox.isMuted else { return }
        requestBox.setMuted(muted)
        if muted {
            AppState.shared.micLevel = 0
            if Self.isListeningMeterActiveForAudioTap {
                onListeningVoiceLevel?(0)
            }
        } else {
            SileroVADController.shared.resetStreamState()
            resetSmartTurnPauseState(clearAudio: true)
            // Advance SpeechAnalyzer / Earlybird timeline cutoff cleanly on unmute so zero pre-TTS text leaks forward!
            if usingEarlybird {
                EarlybirdLocalSTT.shared.resetStream()
                requestBox.resetEarlybirdGate()
                latestEarlybirdUpdate = nil
            } else if usingModernAnalyzer, #available(macOS 26.0, *), let engine = modernEngineBox as? ModernSpeechEngine {
                engine.resetTranscriptBuffer()
            }
            lastProcessedTranscriptLength = 0
        }
    }

    /// Shared `AVAudioPlayerNode` routed through `audioEngine -> mainMixerNode -> outputNode` while
    /// VoiceProcessingIO AEC is active, so `AUVoiceIO` receives the exact far-end TTS reference signal.
    /// Returns `nil` when AEC isn't active (e.g. headphones/Bluetooth or engine stopped).
    public var sharedTTSPlayerNode: AVAudioPlayerNode? {
        guard isRunning, voiceProcessingEnabled, ttsGraphConnected,
              ttsPlayerNode.engine === audioEngine, audioEngine.isRunning else {
            return nil
        }
        return ttsPlayerNode
    }

    /// Returns `true` when the active macOS default output device is Bluetooth (e.g. AirPods/headset)
    /// or headphones, where acoustic echo is absent and enabling `AUVoiceIO` would degrade audio quality.
    public nonisolated static func isOutputHeadphonesOrBluetooth() -> Bool {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return false
        }

        var transport: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &transportAddr),
           AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transport) == noErr {
            if transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE {
                return true
            }
            if transport == kAudioDeviceTransportTypeBuiltIn {
                var dataSource: UInt32 = 0
                var dsSize = UInt32(MemoryLayout<UInt32>.size)
                var dsAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDataSource,
                    mScope: kAudioObjectPropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain
                )
                if AudioObjectHasProperty(deviceID, &dsAddr),
                   AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr,
                   dataSource == 0x6864706E { // 'hdpn'
                    return true
                }
            }
        }

        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &nameAddr) {
            let status = withUnsafeMutablePointer(to: &nameRef) { ptr in
                AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, ptr)
            }
            if status == noErr, let cfName = nameRef?.takeRetainedValue() {
                let lower = (cfName as String).lowercased()
                if lower.contains("airpods")
                    || lower.contains("headphone")
                    || lower.contains("headset")
                    || lower.contains("earpods")
                    || lower.contains("beats") {
                    return true
                }
            }
        }
        return false
    }

    private func attachSharedTTSPlayerIfNeeded() {
        if ttsPlayerNode.engine == nil {
            audioEngine.attach(ttsPlayerNode)
        }
        audioEngine.connect(ttsPlayerNode, to: audioEngine.mainMixerNode, format: Self.ttsPlaybackFormat)
        audioEngine.connect(audioEngine.mainMixerNode, to: audioEngine.outputNode, format: nil)
        ttsGraphConnected = true
    }

    private func detachSharedTTSPlayerIfNeeded() {
        if ttsPlayerNode.engine === audioEngine {
            ttsPlayerNode.stop()
            audioEngine.detach(ttsPlayerNode)
        }
        if ttsGraphConnected {
            audioEngine.disconnectNodeOutput(audioEngine.mainMixerNode)
            ttsGraphConnected = false
        }
    }

    private func updateVoiceProcessingDucking(active: Bool) {
        guard voiceProcessingEnabled else { return }
        audioEngine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                enableAdvancedDucking: false,
                duckingLevel: active ? .mid : .min
            )
    }

    private func disableVoiceProcessingNow() {
        guard voiceProcessingEnabled else { return }
        pendingDisableVoiceProcessing = false
        isReconfiguringForAEC = true
        lastSelfReconfigureAt = CFAbsoluteTimeGetCurrent()
        defer {
            isReconfiguringForAEC = false
            lastSelfReconfigureAt = CFAbsoluteTimeGetCurrent()
        }
        updateVoiceProcessingDucking(active: false)
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        detachSharedTTSPlayerIfNeeded()
        if audioEngine.inputNode.isVoiceProcessingEnabled {
            try? audioEngine.inputNode.setVoiceProcessingEnabled(false)
        }
        if audioEngine.outputNode.isVoiceProcessingEnabled {
            try? audioEngine.outputNode.setVoiceProcessingEnabled(false)
        }
        voiceProcessingEnabled = false
        if isRunning, let fmt = installAudioEngineTapAndStart() {
            activeInputFormat = fmt
            rewireActiveSpeechBackend(for: fmt)
        }
    }

    /// C8: Hold-to-Talk Push-to-Talk key-down — starts capturing immediately with zero wake word and holds open until key-up.
    public func beginPushToTalkCapture() {
        guard !capturedViaPushToTalk, !AppState.shared.isPrivacyPaused else { return }
        let mode = AppState.shared.pushToTalkMode
        if DarianTTSPlayer.shared.isSpeaking {
            DarianTTSPlayer.shared.stop(unmuteImmediately: true, skipEchoTail: true)
        }
        AppState.shared.isSessionAwake = true
        resetOpenSessionIdleTimer()
        if !isRunning {
            startListening()
        } else {
            beginRecognitionSession()
        }
        capturedViaPushToTalk = true
        pttModeAtCapture = mode
        requestBox.markFreshManualStart(marginSeconds: 0.20)
        activateCommandCapture(initialCommand: "", asSteering: false, viaWakeWord: false, manualTrigger: true, baseline: "")
        // User controls endpoint via key release — cancel silence timer while holding key
        silenceTimer?.cancel()
        silenceTimer = nil
        AppState.shared.liveStatusText = (mode == .smartDictation) ? "Dictating" : "Listening"
        StatusPillController.shared.syncNow(appState: AppState.shared)
    }

    /// C8: Hold-to-Talk Push-to-Talk key-up — brief 140 ms grace window so soft final syllables aren't clipped.
    public func endPushToTalkCapture() {
        guard capturedViaPushToTalk else { return }
        guard isCommandActive else {
            capturedViaPushToTalk = false
            return
        }
        let gen = sessionGeneration
        let graceMs: UInt64 = (!latestCommandText.isEmpty || usingEarlybird) ? 140 : 180
        silenceTimer?.cancel()
        silenceTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: graceMs * 1_000_000)
            guard !Task.isCancelled, let self, self.isCommandActive, self.sessionGeneration == gen else { return }
            self.commitCommand()
        }
    }

    /// Cancel any in-flight cloud/Parakeet transcription refinement immediately on emergency stop.
    public func cancelPendingCloudSTT() {
        cloudRefineTask?.cancel()
        cloudRefineTask = nil
        steeringRefineTask?.cancel()
        steeringRefineTask = nil
        confirmationVerifyTask?.cancel()
        confirmationVerifyTask = nil
        activeCloudRefineID = UUID()
        isCommittingCommand = false
    }

    /// Consume the 16 kHz mono WAV clip of the most recently committed open-session voice command
    /// (for Gemini Decision 2 audio-tonality triage). Clears immediately so stale audio is never reused.
    public func consumeLatestCommandWAV() -> Data? {
        defer { lastCommittedWAVData = nil }
        return lastCommittedWAVData
    }

    /// Called by `JarvisOrchestrator` when a command is launched externally (Notch Bar / Settings) so a stale
    /// voice capture timer can never overwrite the active task's phase to `.sleeping`.
    public func cancelPendingCaptureForExternalCommand() {
        silenceTimer?.cancel()
        silenceTimer = nil
        resetSmartTurnPauseState(clearAudio: true)
        requestBox.markCommandCommitted()
        cloudRefineTask?.cancel()
        cloudRefineTask = nil
        confirmationVerifyTask?.cancel()
        confirmationVerifyTask = nil
        activeCloudRefineID = UUID()
        isCommittingCommand = false
        lastCommittedWAVData = nil
        invalidateFinalPass()
        if isCommandActive {
            isCommandActive = false
            isSteeringCapture = false
            latestCommandText = ""
            lastNormalizedCommand = ""
            hasSentEndAudioFlush = false
            beginRecognitionSession()
        }
    }

    /// Called by `JarvisOrchestrator` when a task finishes and returns to `.sleeping`: clears accumulated
    /// background speech from `SpeechAnalyzer` so words spoken while Jarvis was acting never replay as a command!
    public func resetTranscriptBufferForIdle() {
        LiveCaptionState.shared.clear()
        if !isCommandActive {
            if pendingDisableVoiceProcessing {
                disableVoiceProcessingNow()
            }
            SileroVADController.shared.resetStreamState()
            resetSmartTurnPauseState(clearAudio: true)
            if usingEarlybird {
                EarlybirdLocalSTT.shared.resetStream()
                requestBox.resetEarlybirdGate()
                latestEarlybirdUpdate = nil
            } else if usingModernAnalyzer, #available(macOS 26.0, *), let engine = modernEngineBox as? ModernSpeechEngine {
                engine.resetTranscriptBuffer()
            }
            lastProcessedTranscriptLength = 0
            requestBox.markCommandCommitted()
            requestBox.resetVAD()
        }
        if AppState.shared.isSessionAwake {
            resetOpenSessionIdleTimer()
        }
    }

    /// Manually trigger listening (via Option+Space or menu bar) without saying "Jarvis".
    public func triggerManualListen() {
        AppState.shared.isSessionAwake = true
        resetOpenSessionIdleTimer()
        if !isRunning {
            startListening()
        } else {
            beginRecognitionSession()
        }
        requestBox.markFreshManualStart(marginSeconds: 0.20)
        activateCommandCapture(initialCommand: "", asSteering: false, viaWakeWord: false, manualTrigger: true, baseline: "")
    }

    /// Flush any prior buffered transcript and arm a 350 ms guard before accepting verbal confirmation,
    /// preventing stale words from earlier turns from auto-approving a SafetyGate prompt.
    public func resetForConfirmation() {
        confirmationVerifyTask?.cancel()
        confirmationVerifyTask = nil
        confirmationArmedAt = Date().addingTimeInterval(0.35)
        requestBox.markConfirmationStart()
        if isRunning {
            beginRecognitionSession()
        }
    }

    /// Records the next `durationSeconds` of 16 kHz mono PCM from the live ring buffer (zero audio saved to disk)
    /// and passes it to `SpeakerVerifierController` for single-phrase Voice ID enrollment.
    public func captureSpeakerEnrollmentSample(durationSeconds: Double = 2.8) async -> (enrolledCount: Int, completed: Bool) {
        let deviceUID = SpeakerVerifierController.currentDefaultInputDeviceUID()
        let verifier = SpeakerVerifierController.shared
        guard SpeakerVerifierController.isSupportedOnThisOS,
              isRunning,
              audioEngine.isRunning,
              !isEnrollingSpeaker else {
            return (verifier.pendingEnrollmentCount(deviceID: deviceUID), false)
        }
        isEnrollingSpeaker = true
        defer {
            isEnrollingSpeaker = false
            if isRunning {
                beginRecognitionSession()
            }
        }
        let clampedSeconds = min(6.0, max(0.8, durationSeconds))
        let startCursor = requestBox.currentWriteCursor()
        do {
            try await Task.sleep(nanoseconds: UInt64(clampedSeconds * 1_000_000_000))
        } catch {
            return (verifier.pendingEnrollmentCount(deviceID: deviceUID), false)
        }
        guard isRunning else {
            return (verifier.pendingEnrollmentCount(deviceID: deviceUID), false)
        }
        let samples = requestBox.snapshotAudio(from: startCursor)
        requestBox.markCommandCommitted()
        guard !samples.isEmpty else {
            return (verifier.pendingEnrollmentCount(deviceID: deviceUID), false)
        }
        return await verifier.enrollSinglePhrase(pcm16k: samples, deviceID: deviceUID)
    }

    /// Auto-sleep open-session listening after 60s of true inactivity (loops safely if Benson is still working).
    /// The window is shorter in Low Power Mode or under thermal pressure, stays open while a reply
    /// (often a question) is still on screen, and closes with a soft cue instead of silently.
    public func resetOpenSessionIdleTimer() {
        idleSleepTimer?.cancel()
        let idleSeconds = VoicePowerPolicy.current.openSessionIdleSeconds(
            base: VoiceLexicon.active.endpoint.openSessionIdleSeconds
        )
        AppState.shared.openSessionDuration = Double(idleSeconds)
        AppState.shared.openSessionDeadline = Date().addingTimeInterval(Double(idleSeconds))
        idleSleepTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(idleSeconds) * 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                let state = AppState.shared
                guard state.isSessionAwake else { return }
                let isIdle = (state.phase == .sleeping || state.phase == .error)
                    && (!self.isCommandActive || self.isCaptureHeldForMedia)
                    && !JarvisOrchestrator.shared.hasRunningTask
                if isIdle && state.replyText == nil {
                    state.isSessionAwake = false
                    if state.phase == .error { state.phase = .sleeping }
                    SoundCuePlayer.shared.play(.sessionClosed)
                    state.appendLog("Open session auto-slept after \(idleSeconds)s idle")
                    return
                }
                state.openSessionDuration = Double(idleSeconds)
                state.openSessionDeadline = Date().addingTimeInterval(Double(idleSeconds))
            }
        }
    }

    /// Ends the open-mic window right away (the visible indicator's click target).
    public func endOpenSessionNow() {
        guard AppState.shared.isSessionAwake, !JarvisOrchestrator.shared.hasRunningTask else { return }
        idleSleepTimer?.cancel()
        idleSleepTimer = nil
        onSleepListening?()
    }

    private func beginRecognitionSession() {
        guard isRunning else { return }

        // On native Earlybird-29M, reset encoder/decoder KV cache in O(1) — zero audio tap teardown!
        if usingEarlybird {
            sessionGeneration += 1
            silenceTimer?.cancel()
            silenceTimer = nil
            SileroVADController.shared.resetStreamState()
            resetSmartTurnPauseState(clearAudio: true)
            EarlybirdLocalSTT.shared.resetStream()
            self.requestBox.resetEarlybirdGate()
            self.requestBox.resetVAD()
            self.latestEarlybirdUpdate = nil
            self.lastProcessedTranscriptLength = 0
            self.forgetTranscript()
            self.stopLivePreview()
            self.isCommandActive = false
            self.isSteeringCapture = false
            self.capturedViaWakeWord = false
            self.capturedViaManualTrigger = false
            self.capturedViaPushToTalk = false
            self.hasFiredSpeculativeTarget = false
            self.hasFiredSpeculativeDraft = false
            self.hasFiredPerceptionWarmup = false
            self.hasSentEndAudioFlush = false
            self.isLiveDictating = false
            self.liveDictationDeclined = false
            self.liveDictatedWords = []
            self.liveDictationPrefixTyped = false
            self.liveScrolledStepCount = 0
            self.isLiveScrollingPure = false
            self.baselineTextBeforeCapture = ""
            self.latestCommandText = ""
            self.lastNormalizedCommand = ""
            self.lastCommandChangedAt = 0
            if self.pendingDisableVoiceProcessing && !self.isTTSBargeInActive {
                self.disableVoiceProcessingNow()
            }
            return
        }

        // On macOS 26+ SpeechAnalyzer, reset the transcript buffer with CMTime cutoff in O(1) — zero teardown!
        if usingModernAnalyzer {
            sessionGeneration += 1
            silenceTimer?.cancel()
            silenceTimer = nil
            SileroVADController.shared.resetStreamState()
            resetSmartTurnPauseState(clearAudio: true)
            if #available(macOS 26.0, *), let engine = modernEngineBox as? ModernSpeechEngine {
                engine.resetTranscriptBuffer()
            }
            self.requestBox.resetVAD()
            self.lastProcessedTranscriptLength = 0
            self.forgetTranscript()
            self.stopLivePreview()
            self.isCommandActive = false
            self.isSteeringCapture = false
            self.capturedViaWakeWord = false
            self.capturedViaManualTrigger = false
            self.capturedViaPushToTalk = false
            self.hasFiredSpeculativeTarget = false
            self.hasFiredSpeculativeDraft = false
            self.hasFiredPerceptionWarmup = false
            self.hasSentEndAudioFlush = false
            self.isLiveDictating = false
            self.liveDictationDeclined = false
            self.liveDictatedWords = []
            self.liveDictationPrefixTyped = false
            self.liveScrolledStepCount = 0
            self.isLiveScrollingPure = false
            self.baselineTextBeforeCapture = ""
            self.latestCommandText = ""
            self.lastNormalizedCommand = ""
            self.lastCommandChangedAt = 0
            if self.pendingDisableVoiceProcessing && !self.isTTSBargeInActive {
                self.disableVoiceProcessingNow()
            }
            return
        }

        guard let recognizer else { return }

        sessionGeneration += 1
        let gen = sessionGeneration

        restartTimer?.cancel()
        silenceTimer?.cancel()
        resetSmartTurnPauseState(clearAudio: true)
        recognitionTask?.cancel()
        recognitionTask = nil
        requestBox.set(nil)
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        if self.pendingDisableVoiceProcessing && !self.isTTSBargeInActive {
            self.disableVoiceProcessingNow()
            if self.recognitionTask != nil {
                return
            }
        }

        // Periodically retry on-device recognition after temporary cooldown instead of disabling forever
        if !preferOnDevice && Date() >= onDeviceCooldownUntil {
            preferOnDevice = true
            consecutiveOnDeviceErrors = 0
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if preferOnDevice && recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        // `.search` emits partial command tokens noticeably faster than `.dictation`
        request.taskHint = .search
        request.contextualStrings = Self.contextualStrings(for: AppState.shared.wakeWord)
        self.recognitionRequest = request
        self.requestBox.set(request)
        self.lastProcessedTranscriptLength = 0
        self.isCommandActive = false
        self.isSteeringCapture = false
        self.capturedViaWakeWord = false
        self.capturedViaManualTrigger = false
        self.capturedViaPushToTalk = false
        self.hasFiredSpeculativeTarget = false
        self.hasFiredSpeculativeDraft = false
        self.hasFiredPerceptionWarmup = false
        self.hasSentEndAudioFlush = false
        self.isLiveDictating = false
        self.liveDictationDeclined = false
        self.liveDictatedWords = []
        self.liveDictationPrefixTyped = false
        self.liveScrolledStepCount = 0
        self.isLiveScrollingPure = false
        self.baselineTextBeforeCapture = ""
        self.latestCommandText = ""
        self.lastNormalizedCommand = ""
        self.lastCommandChangedAt = 0

        recognitionTask = AudioCallbackBridge.startRecognitionTask(recognizer: recognizer, request: request) { text, isFinal, errMsg in
            Task { @MainActor in
                let manager = WakeAndSTTManager.shared
                guard manager.isRunning, manager.sessionGeneration == gen else { return }

                if let text, !text.isEmpty {
                    manager.consecutiveOnDeviceErrors = 0
                    manager.handleTranscript(text, isFinal: isFinal)
                }

                if let errMsg {
                    manager.handleRecognitionError(errMsg, gen: gen)
                } else if isFinal {
                    if manager.isCommandActive && !manager.latestCommandText.isEmpty {
                        manager.commitCommand()
                    } else {
                        manager.scheduleSessionRestart(expectedGen: gen, delayMs: 60)
                    }
                }
            }
        }

        // Apple Speech caps single tasks around 60s; recycle cleanly every 45s while sleeping.
        recycleTimer?.cancel()
        recycleTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard !Task.isCancelled, let self, self.isRunning, self.sessionGeneration == gen else { return }
            if !self.isCommandActive {
                self.beginRecognitionSession()
            }
        }
    }

    private func handleRecognitionError(_ errMsg: String, gen: Int) {
        let low = errMsg.lowercased()
        let isBenignSilence = low.contains("no speech detected") || low.contains("canceled") || low.contains("cancelled")

        if !isBenignSilence && errMsg != lastLoggedError {
            lastLoggedError = errMsg
            AppState.shared.appendLog("STT notice: \(errMsg)")
        }

        if !isBenignSilence && preferOnDevice {
            consecutiveOnDeviceErrors += 1
            if consecutiveOnDeviceErrors >= 2 {
                preferOnDevice = false
                onDeviceCooldownUntil = Date().addingTimeInterval(300)
                AppState.shared.appendLog("Temporarily using standard Apple Speech (will retry on-device in 5m)")
            }
        }

        if isCommandActive && !latestCommandText.isEmpty {
            commitCommand()
        } else {
            let backoff: UInt64 = isBenignSilence ? 100 : 500
            scheduleSessionRestart(expectedGen: gen, delayMs: backoff)
        }
    }

    private func scheduleSessionRestart(expectedGen: Int, delayMs: UInt64) {
        restartTimer?.cancel()
        restartTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled, let self, self.isRunning, self.sessionGeneration == expectedGen else { return }
            self.beginRecognitionSession()
        }
    }

    // MARK: - Local Acoustic VAD Fast-Endpointing & Draft-and-Cancel

    private func resetSmartTurnPauseState(clearAudio: Bool = false) {
        smartTurnTask?.cancel()
        smartTurnTask = nil
        smartTurnStartedAt = 0
        smartTurnPauseToken &+= 1
        smartTurnEvaluatedToken = -1
        smartTurnLastProb = nil
        if clearAudio {
            SmartTurnController.shared.resetAudioBuffer()
        }
    }

    private func handleSpeechResumed() {
        resetSmartTurnPauseState(clearAudio: false)
        hasFiredPerceptionWarmup = false
        lastAcousticSilenceMs = 0
        invalidateFinalPass()
        if hasFiredSpeculativeDraft {
            hasFiredSpeculativeDraft = false
            onSpeculativeDraftCancelled?()
        }
        // Cancellable flush: if user paused for a breath and immediately resumed speaking, abort the commit!
        if isCommandActive && hasSentEndAudioFlush {
            hasSentEndAudioFlush = false
            lastCommandChangedAt = CFAbsoluteTimeGetCurrent()
            let waitMs = Self.recommendedSilenceMs(for: latestCommandText)
            resetSilenceCommitTimer(ms: waitMs)
        }
    }

    /// The recognizer starts a new transcript: nothing in it was heard before now.
    private func forgetTranscript() {
        lastTranscriptLength = 0
        utteranceTextStart = 0
        transcriptHasHeldWords = false
        decidedHeldWords = ""
    }

    private func handleEarlybirdIdleSilence() {
        guard isRunning, usingEarlybird, !isCommandActive, AppState.shared.phase != .confirming else { return }
        guard requestBox.resetEarlybirdGateIfIdle() else { return }
        resetSmartTurnPauseState(clearAudio: true)
        EarlybirdLocalSTT.shared.resetStream()
        latestEarlybirdUpdate = nil
        lastProcessedTranscriptLength = 0
        forgetTranscript()
    }

    /// Pillar 5.2: Sub-100 ms Earlybird partial interrupt reflex for `"stop"`, `"wait"`, `"cancel"`, and `"undo"`.
    public enum EarlyInterruptReflex: Equatable, Sendable {
        case stop
        case undo
    }

    /// Evaluates a live ASR transcript for an immediate interrupt reflex without waiting for VAD silence.
    /// - During `.acting`/`.thinking`: fires `.stop` on explicit stop intents (`"stop"`, `"stop benson"`, etc.), as
    ///   soon as a partial says it. Never aborts on `"wait"`, `"hold on"` or bare `"cancel"` (`"cancel the
    ///   subscription"`), which `VoiceHoldPolicy` holds and re-plans with.
    /// - `"cancel that"`, `"never mind"` and `"undo that"` count only once the utterance is final (`isFinal`): a
    ///   partial "never mind" may still go on ("never mind, the other one"), and that correction re-plans through
    ///   the voice hold instead of stopping the task.
    /// - For `.undo`: fires ONLY on exact `"undo that"` / `"revert that"` (never bare `"undo"`), and ONLY
    ///   while actively listening (`.listening`) OR explicitly addressed with the wake word while `.sleeping`.
    public nonisolated static func earlyInterruptReflex(
        for text: String,
        phase: JarvisPhase,
        isLiveDictating: Bool,
        canUndoLastTask: Bool,
        wakeWord: String,
        isFinal: Bool = true
    ) -> EarlyInterruptReflex? {
        guard !isLiveDictating else { return nil }
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let clean = text.lowercased().trimmingCharacters(in: trimChars)
        guard !clean.isEmpty else { return nil }
        let wakeDirectedBody = extractAfterWakeWord(in: clean, wakeWord: wakeWord, requireDirectAddress: true)?
            .trimmingCharacters(in: trimChars)
        let body = (wakeDirectedBody ?? clean).trimmingCharacters(in: trimChars)
        guard !body.isEmpty else { return nil }

        if phase == .acting || phase == .thinking {
            if isExplicitStopIntent(clean, wakeWord: wakeWord) {
                return .stop
            }
            if isFinal, ["cancel that", "never mind", "nevermind"].contains(body) {
                return .stop
            }
        }

        if isFinal, canUndoLastTask {
            if phase == .listening {
                if ["undo that", "revert that"].contains(body) {
                    return .undo
                }
            } else if phase == .sleeping, let wakeBody = wakeDirectedBody {
                if ["undo that", "revert that"].contains(wakeBody) {
                    return .undo
                }
            }
        }
        return nil
    }

    private func handleEarlybirdUpdate(_ update: EarlybirdUpdate) {
        guard !isCommittingCommand else { return }
        latestEarlybirdUpdate = update
        if !update.text.isEmpty {
            let appState = AppState.shared
            if let reflex = Self.earlyInterruptReflex(
                for: update.text,
                phase: appState.phase,
                isLiveDictating: isLiveDictating,
                canUndoLastTask: appState.canUndoLastTask,
                wakeWord: appState.wakeWord,
                isFinal: false
            ) {
                LiveCaptionState.shared.clear()
                switch reflex {
                case .stop:
                    lastEmergencyStopAt = CFAbsoluteTimeGetCurrent()
                    onEmergencyStop?()
                    beginRecognitionSession()
                    return
                case .undo:
                    onQuickUndo?()
                    beginRecognitionSession()
                    return
                }
            }
            handleTranscript(update.text, isFinal: false)
        }

        // Next-word `guess` pre-open boost: only fire when Earlybird's latest committed words AND predicted continuation are confident.
        if isCommandActive,
           mayActOnLiveWords,
           !isSteeringCapture,
           !isLiveDictating,
           !hasFiredSpeculativeTarget,
           !latestCommandText.isEmpty,
           !update.guess.isEmpty,
           Self.isEarlybirdConfidentForSpeculativePreOpen(update) {
            let confidentGuess = update.guess.prefix(while: { $0.confidence >= 0.85 }).map(\.text)
            if !confidentGuess.isEmpty {
                let predicted = latestCommandText + " " + confidentGuess.joined(separator: " ")
                if let target = Self.extractSpeculativeTarget(from: predicted) {
                    hasFiredSpeculativeTarget = true
                    onSpeculativeTarget?(target)
                }
            }
        }
    }

    private func handleAcousticSilence(silenceMs: Int) {
        guard isCommandActive, !capturedViaPushToTalk, !latestCommandText.isEmpty else { return }
        lastAcousticSilenceMs = silenceMs
        let mayAct = mayActOnLiveWords

        let now = CFAbsoluteTimeGetCurrent()
        let sinceTextMs = Int((now - lastCommandChangedAt) * 1000.0)
        // Whether the command is finished is judged on the final pass once it is in: the live words come from a much
        // smaller model, and one it got wrong ("scroll to" for "scroll down") reads as a sentence that goes on.
        let finalWords = finalPass?.text
        let words = finalWords ?? latestCommandText
        let isTrailing = Self.hasTrailingContinuationWord(words)
        let wordCount = words.split(separator: " ").count

        // 0. Zero-LLM-cost Turn-1 Perception Warmup (AX + CDP + Screenshot) on a ~130 ms pause
        // so warmup overlaps cleanly BEFORE Smart Turn (200 ms) commits!
        let endpointCfg = VoiceLexicon.active.endpoint
        let engineCfg = usingEarlybird ? endpointCfg.earlybird : endpointCfg.apple
        if mayAct, !requiresVerificationBeforeLiveActions,
           !isSteeringCapture && !isLiveDictating && !isLiveScrollingPure && !hasFiredPerceptionWarmup && !isTrailing,
           silenceMs >= endpointCfg.perceptionWarmupMs, sinceTextMs >= 80,
           wordCount >= 2,
           !Self.looksLikeThirdPersonOrHypothetical(latestCommandText) {
            hasFiredPerceptionWarmup = true
            onPerceptionWarmup?(latestCommandText)
        }

        // 1. This Mac's final pass on the whole utterance so far, during the end-of-speech wait (reused at commit).
        if !isLiveDictating && silenceMs >= Self.finalPassStartSilenceMs
            && (wordCount <= OpenMicMediaPolicy.maxLocalCommandWords || !isCaptureHeldForMedia) {
            startFinalPassIfNeeded()
        }

        // 2. Skydive-style Draft-and-Cancel. Without the voice pack the live transcript is final, so the draft
        // starts on it directly. Otherwise the draft starts on the final pass's text.
        let fromOpenNow = !capturedViaWakeWord && !capturedViaManualTrigger && AppState.shared.isSessionAwake
        let draftEligible = mayAct && !isSteeringCapture && !isLiveDictating && !isLiveScrollingPure && liveScrolledStepCount == 0
            && !hasFiredSpeculativeDraft && !isTrailing && !requiresVerificationBeforeLiveActions
            && silenceMs >= engineCfg.speculativeDraftMs && sinceTextMs >= 100
            && wordCount >= 4
            && !Self.looksLikeThirdPersonOrHypothetical(latestCommandText)
            && !VoicePowerPolicy.current.isConstrained
        if draftEligible {
            if shouldUseSpeculativeDraft() {
                hasFiredSpeculativeDraft = true
                onSpeculativeDraftReady?(latestCommandText, fromOpenNow)
            } else if let pass = finalPass {
                hasFiredSpeculativeDraft = true
                draftFromFinalPass(pass, fromOpenSession: fromOpenNow)
            }
        }

        // 2. Prosodic Acoustic VAD endpointing:
        // - Pure live scroll resets ultra-fast (240 ms) so follow-up "more / up" works back-to-back seamlessly!
        // - Earlybird-29M is already −90 ms ahead -> ultra-snappy 320 ms on complete >=4-word commands!
        // - Generous 2200 ms on trailing connectors/fillers ("and", "of", "uh", "um") so we never cut mid-thought
        // Complete, safe instant commands ("open YouTube", "next tab") commit after ~300 ms; other
        // one or two word fragments keep the longer wait because they are usually unfinished.
        var targetSilenceMs = VoiceEndpointPolicy.targetSilenceMs(
            for: words,
            context: VoiceEndpointPolicy.Context(
                usingEarlybird: usingEarlybird,
                isSteering: isSteeringCapture,
                isLiveDictating: isLiveDictating,
                isPureLiveScroll: isLiveScrollingPure && liveScrolledStepCount > 0
            )
        )

        // Optional CoreML Smart Turn v3.2 prosodic end-of-turn detector (runs at most once per pause, and
        // only on utterances long enough for it to judge; see `SmartTurnController.targetSilenceMs`).
        if SmartTurnController.shared.isReadyForInference,
           SmartTurnController.judges(partial: words),
           !(isLiveScrollingPure && liveScrolledStepCount > 0),
           !isLiveDictating,
           !hasSentEndAudioFlush,
           silenceMs >= 180 {
            let token = smartTurnPauseToken
            if smartTurnEvaluatedToken != token && smartTurnTask == nil {
                smartTurnEvaluatedToken = token
                let gen = sessionGeneration
                let evalStartedAt = now
                smartTurnStartedAt = now
                smartTurnTask = Task { @MainActor [weak self] in
                    let prob = await SmartTurnController.shared.predictEndOfTurn()
                    guard !Task.isCancelled, let self, self.isCommandActive,
                          self.sessionGeneration == gen, self.smartTurnPauseToken == token else { return }
                    self.smartTurnTask = nil
                    self.smartTurnStartedAt = 0
                    self.smartTurnLastProb = prob
                    // A confident "finished" may commit sooner; Smart Turn never makes Benson wait longer.
                    if let prob, prob >= SmartTurnController.defaultThreshold {
                        let elapsedMs = max(0, Int((CFAbsoluteTimeGetCurrent() - evalStartedAt) * 1000.0))
                        self.handleAcousticSilence(silenceMs: silenceMs + elapsedMs)
                    }
                }
            }
            if let prob = smartTurnLastProb {
                targetSilenceMs = SmartTurnController.targetSilenceMs(
                    baseMs: targetSilenceMs,
                    probability: prob,
                    partial: words
                )
            }
        }

        // The live words may still be catching up; the final pass has heard everything already.
        let minSinceTextMs = finalWords != nil ? 0 : (isLiveScrollingPure && liveScrolledStepCount > 0) ? 80 : engineCfg.minSinceTextMs
        let smartTurnElapsedMs = (smartTurnTask != nil && smartTurnStartedAt > 0)
            ? Int((now - smartTurnStartedAt) * 1000.0)
            : 0
        if silenceMs >= targetSilenceMs
            && sinceTextMs >= minSinceTextMs
            && !hasSentEndAudioFlush
            && (smartTurnTask == nil || smartTurnElapsedMs >= 120) {
            hasSentEndAudioFlush = true
            if isLiveScrollingPure && liveScrolledStepCount > 0 {
                commitCommand()
                return
            }
            // ZERO-FLUSH EARLYBIRD / PARAKEET / OPENAI PATH: skip the 220 ms Apple Speech flush wait!
            if usingEarlybird {
                commitCommand()
                return
            }
            // The command is heard again anyway (voice pack, Apple's recognizer or the cloud): no flush wait.
            if !isSteeringCapture && !isLiveDictating
                && (canTranscribeCommandsLocally || AppState.shared.effectiveTranscriptionMode.sendsAudio) {
                commitCommand()
                return
            }
            if usingModernAnalyzer {
                if #available(macOS 26.0, *), let engine = modernEngineBox as? ModernSpeechEngine {
                    engine.flushCurrentUtterance()
                }
            }
            // Note: On legacy SFSpeechRecognizer, avoid calling `recognitionRequest?.endAudio()` on tentative
            // pauses because `endAudio()` permanently closes the request if the user resumes speaking!
            // Allow 150 ms for flushed tokens to arrive (aborted automatically if user resumes speaking!)
            resetSilenceCommitTimer(ms: 150)
        }
    }

    // MARK: - Final pass (this Mac's text, during the end-of-speech wait)

    /// The final pass starts once the speaker has been quiet this long (before any commit can happen).
    nonisolated static let finalPassStartSilenceMs = 150

    /// True when this Mac transcribes commands itself: the voice pack in a language it covers (installed), or
    /// Apple's recognizer in one it does not.
    private var canTranscribeCommandsLocally: Bool {
        if SpeechLanguagePlan.current.appleCommandLocale != nil { return true }
        return SpeechLanguagePlan.current.usesVoicePack && ParakeetLocalSTT.isModelDownloaded()
    }

    /// Runs this Mac's pass on the whole utterance so far (wake word cut out of the audio) as soon as the speaker
    /// pauses, once per pause. Speech that resumes invalidates it (`handleSpeechResumed`); a commit reuses it.
    private func startFinalPassIfNeeded() {
        guard finalPass == nil, isCommandActive, canTranscribeCommandsLocally else { return }
        let windowStart = requestBox.currentCommandStartCursor()
        let window = requestBox.snapshotRecognitionAudio()
        guard window.count >= 4_800 else { return }
        let wakeWord = AppState.shared.wakeWord
        let viaWake = capturedViaWakeWord
        let knownCut = utteranceWakeCut.flatMap { $0.windowStart == windowStart ? $0.samples : nil }
        let appleLocale = SpeechLanguagePlan.current.appleCommandLocale
        let appleTerms = appleLocale == nil ? [] : currentSTTContext(wakeWord: wakeWord).appleTerms
        finalPassCounter &+= 1
        let id = finalPassCounter
        let task = Task { @MainActor in
            await CommandTranscriber.localPass(
                window: window,
                viaWakeWord: viaWake,
                wakeWord: wakeWord,
                knownWakeCut: knownCut,
                appleLocale: appleLocale,
                appleTerms: appleTerms
            )
        }
        finalPass = FinalPass(id: id, sessionGen: sessionGeneration, windowStart: windowStart, windowSamples: window.count,
                              lastSpeechCursor: requestBox.lastSpeechCursor(), task: task)
        Task { @MainActor [weak self] in
            let pass = await task.value
            guard let self else { return }
            if self.finalPass?.id == id, self.isCommandActive, pass.wakeCutSamples != nil { self.wakeWordNeedsProof = false }
            if self.finalPass?.id == id, self.isCommandActive, pass.status == .text {
                self.finalPass?.text = pass.text
                // The page moves as the words are heard, by whichever engine heard them right.
                if self.mayActOnLiveWords, !self.isSteeringCapture, !self.isLiveDictating, !self.capturedViaPushToTalk,
                   !self.requiresVerificationBeforeLiveActions {
                    self.processLiveScrollPartial(pass.text, fullText: pass.text)
                }
            }
            if self.finalPass?.id == id, self.isCommandActive, self.previewTask != nil, pass.status == .text, self.mayActOnLiveWords {
                self.show(self.previewText.settle(pass.text))
            }
            // The wake word sits at the start of the window: later passes of this utterance skip finding it.
            if let cut = pass.wakeCutSamples { self.utteranceWakeCut = (windowStart, cut) }
        }
    }

    /// Starts the speculative draft on the final pass's text once it is ready (same pause, nothing resumed).
    private func draftFromFinalPass(_ pass: FinalPass, fromOpenSession: Bool) {
        let liveText = latestCommandText
        let gen = sessionGeneration
        Task { @MainActor [weak self] in
            let local = await pass.task.value
            guard let self, let current = self.finalPass, current.id == pass.id,
                  self.isCommandActive, self.sessionGeneration == gen, self.hasFiredSpeculativeDraft,
                  self.liveScrolledStepCount == 0,
                  !self.wakeWordNeedsProof || local.wakeCutSamples != nil else { return }
            let draftText = local.status == .text ? local.text : liveText
            guard !draftText.isEmpty else { return }
            self.onSpeculativeDraftReady?(draftText, fromOpenSession)
        }
    }

    private func invalidateFinalPass() {
        finalPass = nil
    }

    /// The final pass for the commit, when it covered this window and no speech resumed since it started (the
    /// audio that came after it is the end-of-speech silence).
    private func takeFinalPassForCommit(windowSamplesNow: Int) -> Task<LocalCommandPass, Never>? {
        defer { finalPass = nil }
        guard let current = finalPass, current.sessionGen == sessionGeneration,
              current.windowStart == requestBox.currentCommandStartCursor(),
              windowSamplesNow - current.windowSamples <= 48_000,
              // No speech after the pass began (a resumed word the voice detector heard would be missing from it).
              requestBox.lastSpeechCursor() <= current.lastSpeechCursor + 800 else {
            return nil
        }
        return current.task
    }

    /// This Mac's pass for a commit: the one started at the pause, or a fresh one on `window`.
    private func localPassTask(window: [Int16], windowStart: Int64, viaWakeWord: Bool, wakeWord: String,
                               appleTerms: [String]) -> Task<LocalCommandPass, Never>? {
        guard canTranscribeCommandsLocally, window.count >= 3_200 else { return nil }
        if let prestarted = takeFinalPassForCommit(windowSamplesNow: window.count) {
            return prestarted
        }
        let knownCut = utteranceWakeCut.flatMap { $0.windowStart == windowStart ? $0.samples : nil }
        let appleLocale = SpeechLanguagePlan.current.appleCommandLocale
        return Task { @MainActor in
            await CommandTranscriber.localPass(
                window: window,
                viaWakeWord: viaWakeWord,
                wakeWord: wakeWord,
                knownWakeCut: knownCut,
                appleLocale: appleLocale,
                appleTerms: appleTerms
            )
        }
    }

    // MARK: - Dormant bare wake ("a benson" with nothing after it)

    private func scheduleBareWakeIfQuiet(transcript: String) {
        let key = Self.normalizeForTimerComparison(transcript)
        if pendingBareWakeText == key, pendingBareWakeTask != nil { return }
        pendingBareWakeTask?.cancel()
        pendingBareWakeText = key
        let delayMs = UInt64(max(100, VoiceLexicon.active.wake.ambiguousBareWakeDelayMs))
        let gen = sessionGeneration
        pendingBareWakeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled, let self, self.isRunning, self.sessionGeneration == gen,
                  self.pendingBareWakeText == key, !self.isCommandActive, !AppState.shared.isSessionAwake else {
                return
            }
            self.pendingBareWakeTask = nil
            self.pendingBareWakeText = nil
            AppState.shared.isSessionAwake = true
            self.resetOpenSessionIdleTimer()
            self.activateCommandCapture(
                initialCommand: "",
                asSteering: false,
                viaWakeWord: true,
                manualTrigger: false,
                baseline: transcript
            )
        }
    }

    private func cancelPendingBareWake() {
        pendingBareWakeTask?.cancel()
        pendingBareWakeTask = nil
        pendingBareWakeText = nil
    }

    /// This capture never used the wake word, a hotkey or push-to-talk: nothing happens on it, and nothing about it is
    /// sent anywhere, until `OwnerVoiceGate` has let it through at commit.
    private var requiresVerificationBeforeLiveActions: Bool {
        !capturedViaWakeWord && !capturedViaManualTrigger && !capturedViaPushToTalk
    }

    // MARK: - Something is playing

    /// Follows the session: playback is only watched while the open mic is on.
    private func observeSession() {
        guard stateCancellables.isEmpty else { return }
        MediaPlaybackMonitor.shared.onChange { playing in
            Task { @MainActor in WakeAndSTTManager.shared.handlePlaybackChange(playing: playing) }
        }
        let state = AppState.shared
        state.$isSessionAwake
            .combineLatest(state.$wakeWord)
            .sink { [weak self] isAwake, wakeWord in
                guard let self else { return }
                MediaPlaybackMonitor.shared.setActive(isAwake && self.isRunning && state.requireWakeWordDuringMedia)
                self.syncDormantWakeBias(isSessionAwake: isAwake, wakeWord: wakeWord)
            }
            .store(in: &stateCancellables)
    }

    private func handlePlaybackChange(playing: Bool) {
        hasLoggedHeldSpeech = false
        guard playing else {
            showOpenMicHeld(false)
            return
        }
        ownPauseUptime = nil
        onsetsSinceOwnPause = []
        // The bar says so once it is more than an alert sound; the verdict itself does not wait.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(OpenMicMediaPolicy.shortSoundSeconds * 1_000_000_000))
            guard let self, MediaPlaybackMonitor.shared.isPlaying, self.ownPauseUptime == nil else { return }
            self.showOpenMicHeld(AppState.shared.isSessionAwake)
        }
    }

    private func showOpenMicHeld(_ held: Bool) {
        let state = AppState.shared
        if state.isOpenMicHeldForMedia != held { state.isOpenMicHeldForMedia = held }
        syncDormantWakeBias()
    }

    /// Benson pressed the play/pause key for the user. After a pause, what plays should fall silent now, although the
    /// app may keep its stream open for a while (`OpenMicMediaPolicy.afterOwnPause`).
    func notePlayPauseKeySent(pausing: Bool) {
        onsetsSinceOwnPause = []
        guard pausing else {
            ownPauseUptime = nil
            return
        }
        let at = ProcessInfo.processInfo.systemUptime
        ownPauseUptime = at
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((OpenMicMediaPolicy.ownPauseQuietSeconds + 0.1) * 1_000_000_000))
            guard let self, self.ownPauseUptime == at, AppState.shared.isOpenMicHeldForMedia,
                  self.effectivePlayback(speechStart: ProcessInfo.processInfo.systemUptime).last?.end != nil else { return }
            self.showOpenMicHeld(false)
        }
    }

    /// Playback as it matters for speech that began at `speechStart`.
    private func effectivePlayback(speechStart: Double) -> [PlaybackInterval] {
        let playback = MediaPlaybackMonitor.shared.playback()
        guard !playback.isEmpty, let ownPauseUptime else { return playback }
        // A click or a key since then may have started it again.
        guard !Self.userTouchedTheMac(since: ownPauseUptime + 0.3) else { return playback }
        return OpenMicMediaPolicy.afterOwnPause(playback, pausedAt: ownPauseUptime, onsets: onsetsSinceOwnPause, speechStart: speechStart)
    }

    /// A mouse click, key press or media key by the user's own hand since `uptime` (no permission needed).
    private nonisolated static func userTouchedTheMac(since uptime: Double) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        // 14: NX_SYSDEFINED, the media keys.
        let kinds = [CGEventType.leftMouseDown, .keyDown, CGEventType(rawValue: 14)].compactMap { $0 }
        return kinds.contains { now - CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) > uptime }
    }

    /// Whether what is being heard, unless it names Benson, may be what the speakers play. `start`: when the speech
    /// began, if the voice detector has heard a newer beginning since.
    private func isSpeechHeldForMedia(since start: Double? = nil) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let speechStart = min(start ?? now, lastVoiceOnsetUptime ?? now, now)
        return OpenMicMediaPolicy.verdict(speechStart: speechStart, now: now, playback: effectivePlayback(speechStart: speechStart)) == .held
    }

    /// The user addressed this capture to Benson: by name, a hotkey, a click or push-to-talk.
    private var isCaptureAddressed: Bool {
        capturedViaWakeWord || capturedViaManualTrigger || capturedViaPushToTalk
    }

    /// The current capture may be what the speakers play: it can only become a local command.
    private var isCaptureHeldForMedia: Bool {
        isCommandActive && !isCaptureAddressed && isSpeechHeldForMedia(since: captureSpeechStart)
    }

    /// Whether anything may happen on the words so far: the live preview, the early draft, the screenshot warm-up,
    /// opening a page, typing or scrolling along. Not while something plays, even in a command that began before it.
    private var mayActOnLiveWords: Bool {
        if isCaptureAddressed { return !(capturedViaWakeWord && wakeWordNeedsProof) }
        if let last = effectivePlayback(speechStart: captureSpeechStart).last, last.end == nil { return false }
        return !isSpeechHeldForMedia(since: captureSpeechStart)
    }

    /// The transcript split at the start of the current utterance.
    private func splitAtUtterance(_ fullText: String) -> (before: String, words: String) {
        guard utteranceTextStart > 0, fullText.count >= utteranceTextStart else {
            utteranceTextStart = 0
            return ("", fullText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var cut = fullText.index(fullText.startIndex, offsetBy: utteranceTextStart)
        // The recognizer may have rewritten a word since: never start inside one.
        while cut > fullText.startIndex, cut < fullText.endIndex, !fullText[cut].isWhitespace,
              !fullText[fullText.index(before: cut)].isWhitespace {
            cut = fullText.index(before: cut)
        }
        return (String(fullText[..<cut]), String(fullText[cut...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Open-mic speech while something plays: nothing leaves the voice loop. A short utterance is captured to see
    /// whether it is a local command, once it ends (`commitHeldSpeech`); anything longer is let go at once.
    private func considerHeldSpeech(_ fullText: String) {
        transcriptHasHeldWords = true
        let (before, words) = splitAtUtterance(fullText)
        let count = words.split(whereSeparator: \.isWhitespace).count
        guard count > 0 else { return }
        guard count <= OpenMicMediaPolicy.maxLocalCommandWords else {
            logHeldSpeech()
            watchHeldSpeechForWakeWord()
            return
        }
        guard AppState.shared.phase == .sleeping, !JarvisOrchestrator.shared.hasRunningTask,
              Self.normalizeForTimerComparison(words) != decidedHeldWords else { return }
        activateCommandCapture(initialCommand: words, asSteering: false, viaWakeWord: false, baseline: before)
    }

    /// Playback turned out to be behind the words of this capture: whatever was started on them is taken back.
    private func withdrawLiveWork() {
        stopLivePreview()
        if hasFiredSpeculativeDraft {
            hasFiredSpeculativeDraft = false
            onSpeculativeDraftCancelled?()
        }
        if isLiveDictating {
            isLiveDictating = false
            liveDictationDeclined = true
            liveDictatedWords = []
            onLiveDictationEnd?()
        }
        if AppState.shared.phase == .listening, !JarvisOrchestrator.shared.hasRunningTask {
            AppState.shared.phase = .sleeping
            AppState.shared.liveStatusText = ""
            StatusPillController.shared.syncNow(appState: AppState.shared)
        }
    }

    /// Lets go of a capture that is not for Benson, and keeps listening for the wake word in the same breath.
    private func dropHeldCapture() {
        silenceTimer?.cancel()
        silenceTimer = nil
        withdrawLiveWork()
        invalidateFinalPass()
        resetSmartTurnPauseState(clearAudio: false)
        isCommandActive = false
        isSteeringCapture = false
        captureContinuesLastCommand = false
        latestCommandText = ""
        lastNormalizedCommand = ""
        hasSentEndAudioFlush = false
        lastAcousticSilenceMs = 0
        transcriptHasHeldWords = true
        syncDormantWakeBias()
        logHeldSpeech()
        watchHeldSpeechForWakeWord()
    }

    /// Over a video or music, Earlybird misses the wake word more often than not. While such speech goes on, the voice
    /// pack hears the last few seconds about once a second, on this Mac, for one thing: a direct "Benson, ...". It stops
    /// when the talking stops. Never while dormant.
    private func watchHeldSpeechForWakeWord() {
        guard heldWakeTask == nil, SpeechLanguagePlan.current.usesVoicePack, ParakeetLocalSTT.isModelDownloaded() else { return }
        heldWakeTask = Task { @MainActor [weak self] in
            defer { self?.heldWakeTask = nil }
            var lastPass: ContinuousClock.Instant?
            var heardUpTo: Int64 = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard !Task.isCancelled, let self, self.isRunning, AppState.shared.isSessionAwake, AppState.shared.phase != .confirming,
                      !(self.isCommandActive && self.isCaptureAddressed) else { return }
                let quietMs = self.requestBox.commandSpeech().silenceMs
                let newest = self.requestBox.lastSpeechCursor()
                guard newest > heardUpTo + 3_200 else {
                    if quietMs > 1_500 { return }
                    continue
                }
                // Once a second while the talking goes on, and once more when it pauses.
                let sinceLast = lastPass.map { CommandTranscriber.milliseconds(since: $0) } ?? .max
                guard sinceLast >= 1_000 || quietMs >= 250 else { continue }
                lastPass = .now
                heardUpTo = newest
                let generation = self.sessionGeneration
                // Two voices in one stretch: the voice pack writes down the first and often drops the second. A short
                // stretch has less of the video in front of the name; at a pause a longer one is tried too.
                for seconds in quietMs >= 250 ? [2.6, 4.5] : [2.6] {
                    let recent = self.requestBox.recentRecognitionAudio(seconds: seconds)
                    guard let pass = await ParakeetLocalSTT.shared.transcribeDetailed(pcm16k: recent.samples) else { break }
                    guard !Task.isCancelled, !(self.isCommandActive && self.isCaptureAddressed) else { return }
                    guard self.sessionGeneration == generation else { break }
                    guard let address = WakeWordAudioCut.directAddress(words: pass.words, wakeWord: AppState.shared.wakeWord) else { continue }
                    // A little before the name: the words' times are to the nearest 80 ms.
                    self.wakeFromHeldSpeech(command: address.command, startCursor: recent.start + Int64(max(0, address.startSeconds - 0.16) * 16_000))
                    return
                }
            }
        }
    }

    /// This Mac's pass over a command whose wake word only Earlybird heard, over what plays: with the name in it, or nil
    /// when the voice pack does not hear one. `heardAt`: where in the window Earlybird had just heard it.
    private func withProvenWakeWord(_ local: LocalCommandPass, window: [Int16], heardAt: Int, wakeWord: String) async -> LocalCommandPass? {
        if local.status == .unavailable || local.wakeCutSamples != nil { return local }
        // Heard once more from just before the name, without the video's sentence in front of it.
        let start = heardAt - 17_600
        guard start > 0, window.count - start >= 8_000 else { return nil }
        let again = await CommandTranscriber.localPass(
            window: Array(window[start...]), viaWakeWord: true, wakeWord: wakeWord, knownWakeCut: nil, appleLocale: nil, appleTerms: []
        )
        return again.wakeCutSamples != nil ? again : nil
    }

    /// The wake word was heard over what plays: what follows it is a command like any other.
    private func wakeFromHeldSpeech(command: String, startCursor: Int64) {
        let wakeWord = AppState.shared.wakeWord
        let isMidTask = JarvisOrchestrator.shared.hasRunningTask
        if Self.isDirectSleepCommand(command, wakeWord: wakeWord) {
            onSleepListening?()
            beginRecognitionSession()
            return
        }
        if isMidTask, Self.isExplicitStopIntent(command, wakeWord: wakeWord) {
            lastEmergencyStopAt = CFAbsoluteTimeGetCurrent()
            onEmergencyStop?()
            beginRecognitionSession()
            return
        }
        resetOpenSessionIdleTimer()
        // The live transcript has no wake word in it: the command is about as many of its last words.
        let live = latestEarlybirdUpdate?.text ?? ""
        let words = live.split(whereSeparator: \.isWhitespace)
        let spoken = command.split(whereSeparator: \.isWhitespace).count
        let before = words.count > spoken ? String(live[..<words[words.count - spoken].startIndex]) : ""
        silenceTimer?.cancel()
        activateCommandCapture(initialCommand: command, asSteering: isMidTask, viaWakeWord: true, baseline: before)
        requestBox.markCommandStart(at: startCursor)
        wakeWordNeedsProof = false
    }

    /// One line each time something starts playing and is talked over, without the words. Not for alert sounds.
    private func logHeldSpeech() {
        guard !hasLoggedHeldSpeech, let current = MediaPlaybackMonitor.shared.playback().last else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard (current.end ?? now) - current.start >= OpenMicMediaPolicy.shortSoundSeconds else { return }
        hasLoggedHeldSpeech = true
        AppState.shared.appendLog(
            "Open mic: ignored speech while \(Self.appName(bundleID: current.app)) plays sound (say \"\(AppState.shared.wakeWord)\" first)"
        )
    }

    /// "Brave Browser" for the helper process that plays its sound.
    private static func appName(bundleID: String?) -> String {
        guard let bundleID, !bundleID.isEmpty else { return "another app" }
        let app = bundleID.range(of: ".helper", options: .caseInsensitive).map { String(bundleID[..<$0.lowerBound]) } ?? bundleID
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: app)?.deletingPathExtension().lastPathComponent ?? app
    }

    /// The end of a short utterance while something plays. The voice pack hears it on this Mac: a local command runs, and
    /// anything else is let go. Then nothing is thrown away or started over: over music the pause may not have been one,
    /// and "Benson" may be in it (`watchHeldSpeechForWakeWord`).
    private func commitHeldSpeech(liveText: String, window: [Int16], windowStart: Int64, voiceIDAudio: [Int16]) {
        let wakeWord = AppState.shared.wakeWord
        let words = liveText.split(whereSeparator: \.isWhitespace).count
        decidedHeldWords = Self.normalizeForTimerComparison(liveText)
        transcriptHasHeldWords = true
        guard words <= OpenMicMediaPolicy.maxLocalCommandWords,
              let localTask = localPassTask(window: window, windowStart: windowStart, viaWakeWord: false, wakeWord: wakeWord, appleTerms: []) else {
            invalidateFinalPass()
            logHeldSpeech()
            return
        }
        cloudRefineTask?.cancel()
        let refineID = UUID()
        activeCloudRefineID = refineID
        cloudRefineTask = Task { @MainActor [weak self] in
            let local = await localTask.value
            guard let self else { return }
            defer { if self.activeCloudRefineID == refineID { self.cloudRefineTask = nil } }
            guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
            let heard = local.status == .unavailable ? liveText : local.text
            guard let command = OpenMicMediaPolicy.localCommand(in: heard),
                  !JarvisOrchestrator.shared.hasRunningTask, !(self.isCommandActive && self.isCaptureAddressed) else {
                self.logHeldSpeech()
                // "Benson, ..." that Earlybird missed: the watch finds it, and hears the rest of the sentence out.
                self.watchHeldSpeechForWakeWord()
                return
            }
            // Said without the name while something plays: only the owner's own voice counts.
            guard SpeakerVerifierController.shared.isReadyForVerification, !voiceIDAudio.isEmpty else {
                self.logHeldSpeech()
                return
            }
            let check = await SpeakerVerifierController.shared.verify(
                pcm16k: voiceIDAudio, deviceID: SpeakerVerifierController.currentDefaultInputDeviceUID()
            )
            guard OwnerVoiceGate.Speaker.from(check) == .owner, !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
            self.requestBox.markCommandCommitted()
            self.beginRecognitionSession()
            self.resetOpenSessionIdleTimer()
            AppState.shared.appendLog("STT (\(local.engine.isEmpty ? "live" : local.engine) \(local.latencyMs)ms): \(heard)")
            // Handed over as said to Benson: a local command ("pause") then runs on this Mac, with no model.
            self.dispatchFinalText(command, openSession: false, pttMode: nil, sttBackend: local.engine)
        }
    }

    // MARK: - The words in the bar

    /// While the user speaks a command, hears it so far with the voice pack a few times a second and shows the words
    /// (`LivePreviewText`). Nothing is shown without the voice pack. Dormant, nothing runs.
    private func startLivePreview() {
        stopLivePreview()
        guard SpeechLanguagePlan.current.usesVoicePack, ParakeetLocalSTT.isModelDownloaded() else { return }
        let gen = sessionGeneration
        previewTask = Task { @MainActor [weak self] in
            var lastStart: ContinuousClock.Instant?
            // Where the window starts, past the wake word once it was found and past settled words of a long command.
            var from: Int64?
            var foundWakeWord = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 40_000_000)
                guard !Task.isCancelled, let self, self.isCommandActive, self.sessionGeneration == gen else { return }
                let speech = self.requestBox.commandSpeech()
                guard !self.isLiveDictating, !self.isLiveScrollingPure,
                      self.mayActOnLiveWords || (self.capturedViaWakeWord && self.wakeWordNeedsProof),
                      LivePreviewPolicy.shouldStart(
                        msSinceLastStart: lastStart.map { CommandTranscriber.milliseconds(since: $0) } ?? .max,
                        showsWords: LiveCaptionState.shared.hasText,
                        silenceMs: speech.silenceMs,
                        speechMs: speech.speechMs,
                        isConstrained: VoicePowerPolicy.current.isConstrained
                      ) else { continue }
                lastStart = .now
                let start = from ?? self.requestBox.currentCommandStartCursor()
                var clip = self.requestBox.snapshotRecognitionAudio(from: start)
                guard var pass = await ParakeetLocalSTT.shared.transcribeDetailed(pcm16k: clip) else { continue }
                var clipStart = start
                if !foundWakeWord, from == nil,
                   let cut = WakeWordAudioCut.cutSamples(words: pass.words, wakeWord: AppState.shared.wakeWord,
                                                         clipSamples: clip.count, leadingOnly: !self.capturedViaWakeWord) {
                    // Heard with the name in front, the first word comes out wrong ("switched to Slack").
                    foundWakeWord = true
                    self.wakeWordNeedsProof = false
                    // For the preview only: found in half a sentence, the cut is not exact enough for the final pass
                    // (the owner's word errors went from 1% to 6% with it).
                    clipStart = start + Int64(cut)
                    from = clipStart
                    clip = Array(clip[cut...])
                    guard let again = await ParakeetLocalSTT.shared.transcribeDetailed(pcm16k: clip) else { continue }
                    pass = again
                }
                guard !Task.isCancelled, self.isCommandActive, self.sessionGeneration == gen, self.mayActOnLiveWords else { continue }
                let seconds = Double(clip.count) / 16_000
                self.show(self.previewText.add(self.wordsWithoutWakeWord(pass, isCut: foundWakeWord), windowSeconds: seconds))
                if let dropped = self.previewText.advance(windowSeconds: seconds) {
                    from = clipStart + Int64(dropped * 16_000)
                }
            }
        }
    }

    /// The pass's words without a wake word the cut did not find (nothing said after it yet, or an odd spelling).
    private func wordsWithoutWakeWord(_ pass: LocalTranscription, isCut: Bool) -> [RecognizedWord] {
        guard !isCut else { return pass.words }
        let cleaned = TranscriptHelpers.cleanRefinedTranscript(
            pass.text, wakeWord: AppState.shared.wakeWord, capturedViaWakeWord: capturedViaWakeWord
        )
        return Array(pass.words.suffix(cleaned.split(whereSeparator: \.isWhitespace).count))
    }

    private func show(_ words: LivePreviewText.Display) {
        LiveCaptionState.shared.update(confirmed: words.confirmed, uncertain: words.uncertain)
    }

    private func stopLivePreview() {
        previewTask?.cancel()
        previewTask = nil
        previewText = LivePreviewText()
        LiveCaptionState.shared.clear()
    }

    /// What follows the wake word in open-mic speech, or nil when Benson is not addressed. While something plays it takes
    /// what wakes a sleeping Benson: a video mentions names in the middle of sentences too.
    nonisolated static func openMicAddress(in text: String, wakeWord: String, isHeldForMedia: Bool) -> String? {
        guard isHeldForMedia else {
            return extractAfterWakeWord(in: text, wakeWord: wakeWord, requireDirectAddress: true)
        }
        if case .direct(let command) = classifyDormantWake(in: text, wakeWord: wakeWord) { return command }
        return nil
    }

    /// A spoken approval while something plays: "Benson, go ahead", or "allow" with nothing around it. A video that
    /// says "go ahead" approves nothing.
    nonisolated static func approvesWhileMediaPlays(_ text: String, wakeWord: String) -> Bool {
        if let addressed = extractAfterWakeWord(in: text, wakeWord: wakeWord, requireDirectAddress: true) {
            return confirmationAnswer(in: addressed, lexicon: VoiceLexicon.active) == true
        }
        let said = text.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return confirmWords.contains(said) && !["go ahead", "approved"].contains(said)
    }

    private func explainIgnoredApproval() {
        AppState.shared.appendLog("Heard a yes without the name, so nothing was approved. Click Allow, or say \"\(AppState.shared.wakeWord), allow\".")
    }

    // MARK: - Live Transcript Handling

    private func handleTranscript(_ fullText: String, isFinal: Bool) {
        guard !isEnrollingSpeaker else { return }
        let lower = fullText.lowercased()
        let appState = AppState.shared

        // Speech without the wake word that may come from the speakers (the session awake; asleep, only the wake word
        // counts anyway).
        let isHeldForMedia = appState.isSessionAwake && !(isCommandActive && isCaptureAddressed)
            && isSpeechHeldForMedia(since: isCommandActive ? captureSpeechStart : nil)
        if !isHeldForMedia {
            appState.lastHeardPreview = fullText.split(separator: " ").suffix(8).joined(separator: " ")
        }

        if lower.count < lastProcessedTranscriptLength {
            lastProcessedTranscriptLength = 0
        }
        // While a voice hold is on, tell it what has been said since the speech began. Without one, the first
        // word of fresh speech during a task may start it.
        if JarvisOrchestrator.shared.isVoiceHoldActive {
            var start = voiceHoldTranscriptStart ?? 0
            if lower.count < start { start = 0 }
            voiceHoldTranscriptStart = start
            let from = lower.index(lower.startIndex, offsetBy: min(start, lower.count))
            JarvisOrchestrator.shared.updateVoiceHold(utterance: String(lower[from...]))
        } else {
            voiceHoldTranscriptStart = nil
            startVoiceHoldIfWordsHeard(lower: lower)
        }
        lastTranscriptLength = lower.count
        let tailText: String
        if lower.count > lastProcessedTranscriptLength {
            let idx = lower.index(lower.startIndex, offsetBy: min(lastProcessedTranscriptLength, lower.count))
            tailText = String(lower[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            tailText = ""
        }

        // 1. Highest priority: verbal confirmation gate (with 350ms post-reset arming delay to defeat stale transcripts)
        if appState.phase == .confirming {
            if Date() < confirmationArmedAt {
                lastProcessedTranscriptLength = lower.count
                return
            }
            let answer = Self.confirmationAnswer(in: tailText, lexicon: VoiceLexicon.active)
            if answer == false {
                lastProcessedTranscriptLength = lower.count
                confirmationVerifyTask?.cancel()
                confirmationVerifyTask = nil
                onConfirmationDecision?(false)
                beginRecognitionSession()
                return
            }
            if answer == true,
               !isHeldForMedia || Self.approvesWhileMediaPlays(splitAtUtterance(fullText).words, wakeWord: appState.wakeWord) {
                lastProcessedTranscriptLength = lower.count
                let saidName = Self.extractAfterWakeWord(
                    in: splitAtUtterance(fullText).words, wakeWord: appState.wakeWord, requireDirectAddress: true
                ) != nil
                // With Voice ID enrolled, a spoken approval is only accepted from the enrolled voice,
                // however short it is. A clip too short to verify must be repeated or clicked.
                if SpeakerVerifierController.shared.isReadyForVerification {
                    let recentPCM = requestBox.snapshotConfirmationAudio(maxSeconds: 4.0)
                    let deviceUID = SpeakerVerifierController.currentDefaultInputDeviceUID()
                    let expectedConfirmation = appState.pendingConfirmation
                    confirmationVerifyTask?.cancel()
                    confirmationVerifyTask = Task { @MainActor [weak self] in
                        let check = await SpeakerVerifierController.shared.verifyForApproval(pcm16k: recentPCM, deviceID: deviceUID)
                        guard !Task.isCancelled,
                              let self,
                              AppState.shared.phase == .confirming,
                              AppState.shared.pendingConfirmation == expectedConfirmation else {
                            return
                        }
                        self.confirmationVerifyTask = nil
                        switch check {
                        case .accepted:
                            self.onConfirmationDecision?(true)
                        case .unavailable where saidName:
                            self.onConfirmationDecision?(true)
                        case .unavailable:
                            self.explainIgnoredApproval()
                        case .rejected(let score):
                            AppState.shared.appendLog("Speaker ID rejected confirmation (score=\(String(format: "%.2f", score)))")
                            self.requestBox.markConfirmationStart()
                        case .tooShort:
                            AppState.shared.appendLog("Voice ID could not verify that approval. Say \"allow\" again or click Allow.")
                        }
                    }
                    beginRecognitionSession()
                    return
                }
                if OwnerVoiceGate.approves(speaker: .unknown, saidName: saidName) {
                    onConfirmationDecision?(true)
                } else {
                    explainIgnoredApproval()
                }
                beginRecognitionSession()
                return
            }
            return
        }

        // 1.2 C17d: Natural TTS Barge-In — while Jarvis is speaking with AEC active, let the user
        // cut Jarvis off mid-sentence ONLY with an explicit "stop" or wake word (never casual 3-word speaker echo!).
        if isTTSBargeInActive && DarianTTSPlayer.shared.isSpeaking && !tailText.isEmpty {
            let bargeStop = Self.isExplicitStopIntent(tailText, wakeWord: appState.wakeWord)
            let bargeWake = Self.extractAfterWakeWord(in: fullText, wakeWord: appState.wakeWord, requireDirectAddress: true) != nil
            if bargeStop || bargeWake {
                // Defer AEC teardown and skip VAD/STT stream resets when interrupting TTS with a wake command
                // (since step 4 hasn't flipped `isCommandActive = true` yet on this transcript tick).
                let deferForWake = bargeWake && !bargeStop
                if deferForWake {
                    deferNextBargeInReset = true
                }
                DarianTTSPlayer.shared.stop(unmuteImmediately: true)
                deferNextBargeInReset = false
                if bargeStop {
                    lastProcessedTranscriptLength = lower.count
                    beginRecognitionSession()
                    return
                }
            }
        }

        // 1.5 High priority: explicit multi-word sleep phrases ("stop listening", "go to sleep", "go dormant")
        // Checked BEFORE `stopWords` so "stop listening" puts Jarvis truly dormant instead of only cancelling a turn!
        if !isLiveDictating && appState.isSessionAwake && !tailText.isEmpty,
           !isHeldForMedia || splitAtUtterance(fullText).words.split(whereSeparator: \.isWhitespace).count <= OpenMicMediaPolicy.maxLocalCommandWords {
            let cleanTail = tailText.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            let completingStopListening = (CFAbsoluteTimeGetCurrent() - lastEmergencyStopAt) < 4.5 && cleanTail == "listening"
            if !Self.looksLikeThirdPersonOrHypothetical(fullText) &&
               (Self.matchesUnambiguousSleepPhrase(in: tailText) || completingStopListening) {
                lastProcessedTranscriptLength = lower.count
                lastLiveScrollDirection = nil
                lastLiveScrollAt = 0
                onSleepListening?()
                beginRecognitionSession()
                return
            }
        }

        // 2. High priority: standalone / utterance-final "STOP" / "WAIT" / "CANCEL" / "UNDO" halts or rewinds immediately
        // (Skip during live dictation and never trip on "click the stop button", "don't stop", or "wait for...")
        if let reflex = Self.earlyInterruptReflex(
            for: tailText,
            phase: appState.phase,
            isLiveDictating: isLiveDictating,
            canUndoLastTask: appState.canUndoLastTask,
            wakeWord: appState.wakeWord,
            isFinal: isFinal
        ) {
            lastProcessedTranscriptLength = lower.count
            LiveCaptionState.shared.clear()
            switch reflex {
            case .stop:
                lastEmergencyStopAt = CFAbsoluteTimeGetCurrent()
                onEmergencyStop?()
            case .undo:
                onQuickUndo?()
            }
            beginRecognitionSession()
            return
        }

        // 3. Already capturing an utterance (wake word, Option+Space, or active open session)
        if isCommandActive {
            // If Open-Session passive capture grabbed the first 3 chars of the wake word (e.g. "Ben" -> "Benson"),
            // promote to explicit wake-word capture immediately so the Listening orb pops right up!
            if !isSteeringCapture,
               !capturedViaWakeWord,
               !capturedViaManualTrigger,
               !Self.looksLikeThirdPersonOrHypothetical(fullText),
               let afterWake = Self.openMicAddress(in: fullText, wakeWord: appState.wakeWord, isHeldForMedia: isHeldForMedia),
               !(afterWake.isEmpty && !isHeldForMedia && latestCommandText.split(whereSeparator: { $0.isWhitespace }).count > 2) {
                capturedViaWakeWord = true
                wakeWordNeedsProof = isHeldForMedia
                wakeHeardCursor = requestBox.currentWriteCursor()
                captureContinuesLastCommand = false
                syncDormantWakeBias()
                if previewTask == nil {
                    onSpeechOnset?()
                    startLivePreview()
                }
                AppState.shared.dismissReply()
                AppState.shared.phase = .listening
                StatusPillController.shared.syncNow(appState: AppState.shared)
                if afterWake.isEmpty {
                    latestCommandText = ""
                    lastNormalizedCommand = ""
                    lastCommandChangedAt = CFAbsoluteTimeGetCurrent()
                    SoundCuePlayer.shared.play(.wake)
                    resetSilenceCommitTimer(ms: UInt64(max(500, VoiceLexicon.active.endpoint.emptyWakeListenMs)))
                    return
                }
            }
            let cmd = Self.extractActiveCommand(
                fullText: fullText,
                wakeWord: appState.wakeWord,
                capturedViaWakeWord: capturedViaWakeWord,
                baseline: baselineTextBeforeCapture
            )
            // A capture that may be the speakers talking: nothing happens on its words. It goes on only while it is short
            // enough to be a local command.
            if !isCaptureAddressed, isCaptureHeldForMedia {
                withdrawLiveWork()
                guard cmd.split(whereSeparator: \.isWhitespace).count <= OpenMicMediaPolicy.maxLocalCommandWords, !isSteeringCapture else {
                    dropHeldCapture()
                    return
                }
                let normalized = Self.normalizeForTimerComparison(cmd)
                if !cmd.isEmpty, normalized != lastNormalizedCommand {
                    latestCommandText = cmd
                    lastNormalizedCommand = normalized
                    lastCommandChangedAt = CFAbsoluteTimeGetCurrent()
                    hasSentEndAudioFlush = false
                    resetSmartTurnPauseState(clearAudio: false)
                    resetSilenceCommitTimer(ms: Self.recommendedSilenceMs(for: cmd))
                }
                return
            }
            let mayAct = mayActOnLiveWords
            if !cmd.isEmpty {
                if !Self.looksLikeThirdPersonOrHypothetical(fullText) && Self.matchesUnambiguousSleepPhrase(in: cmd) {
                    onSleepListening?()
                    beginRecognitionSession()
                    return
                }
                if isSteeringCapture && Self.isExplicitStopIntent(cmd, wakeWord: appState.wakeWord) {
                    lastEmergencyStopAt = CFAbsoluteTimeGetCurrent()
                    onEmergencyStop?()
                    beginRecognitionSession()
                    return
                }
                let normalized = Self.normalizeForTimerComparison(cmd)
                let contentActuallyChanged = (normalized != lastNormalizedCommand)
                latestCommandText = cmd

                // Promote the small open-mic pill to the active Listening orb the instant live speech
                // reads as addressed to Benson, so open-mic follow-ups feel just as snappy as wake word.
                if mayAct,
                   !isSteeringCapture,
                   !capturedViaWakeWord,
                   !capturedViaManualTrigger,
                   !requiresVerificationBeforeLiveActions,
                   appState.phase == .sleeping,
                   !JarvisOrchestrator.shared.hasRunningTask,
                   !Self.isTrivialOpenSessionNoise(cmd, wakeWord: appState.wakeWord),
                   OpenMicAddressee.shouldShowListeningOrb(cmd) {
                    appState.phase = .listening
                    StatusPillController.shared.syncNow(appState: appState)
                }

                if contentActuallyChanged {
                    lastNormalizedCommand = normalized
                    lastCommandChangedAt = CFAbsoluteTimeGetCurrent()
                    // Only clear VAD flush & speculative draft on non-final partials so a flushed `isFinal`
                    // result commits immediately instead of resetting the silence timer!
                    if !isFinal {
                        resetSmartTurnPauseState(clearAudio: false)
                        if hasSentEndAudioFlush {
                            hasSentEndAudioFlush = false
                        }
                        // The final pass stays: it is judged by the audio (`takeFinalPassForCommit`), and the live
                        // transcript often catches up on its last word during the pause.
                        if hasFiredSpeculativeDraft {
                            hasFiredSpeculativeDraft = false
                            onSpeculativeDraftCancelled?()
                        }
                    }
                }

                // On macOS 26 SpeechAnalyzer, intermediate clauses can emit `isFinal == true` mid-sentence;
                // only treat `isFinal` as end-of-utterance when our VAD flush is STILL armed (no new non-final words arrived).
                let effectiveFinal = isFinal && (!usingModernAnalyzer || hasSentEndAudioFlush)

                // Option 1: Skydive-style live streaming dictation ("type in the chat what's up guys" types AS you speak!)
                if mayAct && !requiresVerificationBeforeLiveActions && !isSteeringCapture && !liveDictationDeclined {
                    processLiveDictationPartial(cmd, isFinal: effectiveFinal)
                }

                // Instant 0ms live-partial scrolling ("scroll down ... more ... more ... up") — fires AS you speak!
                // Once the final pass has heard a scroll, late words from the small model add nothing to it.
                let isScrollByFinalPass = finalPass?.text.map {
                    Self.parseLiveScroll(from: $0, lastDirection: scrollFlowAtCapture.direction, inScrollFlow: scrollFlowAtCapture.isOn) != nil
                } ?? false
                if mayAct && !isSteeringCapture && !isLiveDictating && !requiresVerificationBeforeLiveActions && !isScrollByFinalPass {
                    processLiveScrollPartial(cmd, fullText: fullText)
                }

                // Skydive-style mid-speech pre-launch for apps/websites (only when multi-word continuation is confident)
                if mayAct && !isSteeringCapture && !isLiveDictating && !isLiveScrollingPure && !hasFiredSpeculativeTarget,
                   !requiresVerificationBeforeLiveActions,
                   Self.isEarlybirdConfidentForSpeculativePreOpen(latestEarlybirdUpdate),
                   let target = Self.extractSpeculativeTarget(from: cmd) {
                    hasFiredSpeculativeTarget = true
                    onSpeculativeTarget?(target)
                }

                // Reset fallback silence timer ONLY on non-final word changes (never while holding Push-to-Talk!)
                if contentActuallyChanged && !effectiveFinal && !capturedViaPushToTalk {
                    let waitMs = Self.recommendedSilenceMs(for: cmd)
                    resetSilenceCommitTimer(ms: waitMs)
                }
            }
            let commitFinal = isFinal && (!usingModernAnalyzer || hasSentEndAudioFlush) && !capturedViaPushToTalk
            if commitFinal && !latestCommandText.isEmpty {
                commitCommand()
            }
            return
        }

        // 4. Wake-word detection (the wake word opens an Active Open Session so it need not be repeated).
        // While dormant, only direct address wakes Benson ("Benson, open ...", "hey Benson"). A mention
        // ("the Benson team", "I told Benson", "Detective Benson") never does.
        let wakeDecision: DormantWakeDecision
        if appState.isSessionAwake {
            wakeDecision = Self.openMicAddress(in: fullText, wakeWord: appState.wakeWord, isHeldForMedia: isHeldForMedia)
                .map { DormantWakeDecision.direct(command: $0) } ?? .none
        } else {
            wakeDecision = Self.classifyDormantWake(in: fullText, wakeWord: appState.wakeWord)
        }
        if wakeDecision == .ambiguousBare {
            // "a benson" and nothing more: wake only if no further words arrive.
            if !Self.looksLikeThirdPersonOrHypothetical(fullText) {
                scheduleBareWakeIfQuiet(transcript: fullText)
            }
            return
        }
        cancelPendingBareWake()
        if case .direct(let afterWake) = wakeDecision {
            if Self.looksLikeThirdPersonOrHypothetical(fullText) {
                if !appState.isSessionAwake {
                    // Stay dormant — ignore third-person/hypothetical talk mentioning the wake word!
                    if pendingDisableVoiceProcessing && !isCommandActive && !isTTSBargeInActive {
                        disableVoiceProcessingNow()
                    }
                    lastProcessedTranscriptLength = lower.count
                    return
                }
                // When already awake, fall through to open-session capture with the full context intact
            } else {
                // Only treat as steering when Orchestrator actually has a running task (NOT during pending cloud/Parakeet STT refine!)
                let isMidTask = JarvisOrchestrator.shared.hasRunningTask
                if !Self.looksLikeThirdPersonOrHypothetical(fullText) && Self.isDirectSleepCommand(afterWake, wakeWord: appState.wakeWord) {
                    onSleepListening?()
                    beginRecognitionSession()
                    return
                }
                if isMidTask && Self.isExplicitStopIntent(afterWake, wakeWord: appState.wakeWord) {
                    lastEmergencyStopAt = CFAbsoluteTimeGetCurrent()
                    onEmergencyStop?()
                    beginRecognitionSession()
                    return
                }
                appState.isSessionAwake = true
                resetOpenSessionIdleTimer()
                activateCommandCapture(
                    initialCommand: afterWake,
                    asSteering: isMidTask,
                    viaWakeWord: true,
                    manualTrigger: false,
                    baseline: fullText
                )
                return
            }
        }

        // 5. Skydive-style Open Session:
        //    - When idle: captures follow-up commands naturally without repeating the wake word
        //    - When actively working: captures live mid-task clarifications/corrections as steering
        //      WITHOUT cancelling the running job or requiring you to repeat the wake word!
        let cleanOpenTail = tailText.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let allowShortScrollCue = isInScrollFlow && cleanOpenTail == "up"
        // "no" and "ok" are two letters: accepted only as answers to a question Benson is showing.
        let allowShortAnswer = ShortAnswerWindow.isOpenNow && ShortAnswerWindow.isShortAnswer(cleanOpenTail)
        if appState.isSessionAwake,
           !isCommittingCommand,
           cloudRefineTask == nil,
           appState.phase != .confirming,
           !DarianTTSPlayer.shared.isSpeaking,
           !tailText.isEmpty {
            if isHeldForMedia {
                considerHeldSpeech(fullText)
                return
            }
            // Words the speakers said earlier in this transcript are not part of the command.
            let (before, spoken) = transcriptHasHeldWords ? splitAtUtterance(fullText) : ("", fullText)
            guard !spoken.isEmpty else { return }
            if appState.phase == .sleeping && !JarvisOrchestrator.shared.hasRunningTask {
                if tailText.count >= 3 || allowShortScrollCue || allowShortAnswer {
                    activateCommandCapture(
                        initialCommand: spoken,
                        asSteering: false,
                        viaWakeWord: false,
                        baseline: before
                    )
                }
            } else if JarvisOrchestrator.shared.hasRunningTask,
                      (cleanOpenTail.count >= 4 && !Self.isTrivialOpenSessionNoise(cleanOpenTail, wakeWord: appState.wakeWord))
                        // "No", "yes", "the other one": short, but a correction while Benson is holding for it.
                        || (JarvisOrchestrator.shared.isVoiceHoldActive
                            && VoiceHoldPolicy.isShortCorrection(cleanOpenTail, wakeWord: appState.wakeWord)) {
                activateCommandCapture(
                    initialCommand: spoken,
                    asSteering: true,
                    viaWakeWord: false,
                    baseline: before
                )
            }
        }
    }

    /// Fires smooth scroll pulses IMMEDIATELY on live partials (0 ms silence wait!) as the user says
    /// "scroll down", "more", "and more", "up", "a bit more", etc., keeping a 10-second Scroll Flow window.
    private func processLiveScrollPartial(_ cmd: String, fullText: String) {
        guard !Self.looksLikeThirdPersonOrHypothetical(fullText) else {
            isLiveScrollingPure = false
            return
        }
        guard let parsed = Self.parseLiveScroll(
            from: cmd,
            lastDirection: lastLiveScrollDirection,
            inScrollFlow: isInScrollFlow
        ) else {
            isLiveScrollingPure = false
            return
        }

        isLiveScrollingPure = parsed.isPureScroll
        guard parsed.steps.count > liveScrolledStepCount else { return }

        for step in parsed.steps[liveScrolledStepCount...] { liveScroll(step) }
        liveScrolledStepCount = parsed.steps.count
        if AppState.shared.isSessionAwake {
            resetOpenSessionIdleTimer()
        }
    }

    private func liveScroll(_ step: LiveScrollStep) {
        lastLiveScrollDirection = step.direction
        lastLiveScrollAt = CFAbsoluteTimeGetCurrent()
        onLiveScroll?(step)
    }

    /// The live words were scrolling and nothing else, and it has been done. The final pass may still be running: a
    /// scroll only it heard is made up for, and something else it heard behind them is carried out.
    private func finishLiveScroll(_ said: String, with pass: Task<LocalCommandPass, Never>?, openSession: Bool) {
        let scrolled = committedLiveScroll
        committedLiveScroll.done = 0
        guard let pass else { return }
        Task { @MainActor [weak self] in
            let heard = await pass.value
            guard let self, heard.status == .text else { return }
            let left = LiveScrollRemainder.of(heard.text, done: scrolled.done, lastDirection: scrolled.direction, inScrollFlow: scrolled.isOn)
            let isScroll = Self.parseLiveScroll(from: heard.text, lastDirection: scrolled.direction, inScrollFlow: scrolled.isOn) != nil
            // "Scroll out" for "scroll up" is the same scroll, heard worse. Several words more are something else.
            let isMore = heard.text.split(separator: " ").count > said.split(separator: " ").count + 1
            guard left.command != nil, isScroll || isMore else {
                for step in left.scrolls { self.liveScroll(step) }
                return
            }
            guard !self.isCommandActive else { return }
            self.committedLiveScroll = scrolled
            AppState.shared.appendLog("STT (after live scrolling): \(heard.text)")
            self.dispatchFinalText(heard.text, openSession: openSession, pttMode: nil)
        }
    }

    /// Computes the newly ready suffix words for live dictation using common-word-prefix alignment
    /// (with trailing-word anchor fallback), preventing dropped or duplicated words when STT rewrites
    /// contractions mid-sentence (e.g. `"I am going"` -> `"I'm going to"`).
    public nonisolated static func liveDictationSuffixWords(
        committed: [String],
        updated: [String],
        commitLimit: Int
    ) -> (newWords: [String], nextCommitted: [String]) {
        let clampedLimit = min(max(0, commitLimit), updated.count)
        let target = Array(updated.prefix(clampedLimit))
        guard !target.isEmpty else { return ([], committed) }
        guard !committed.isEmpty else { return (target, target) }

        func norm(_ w: String) -> String {
            w.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
        }

        let normCommitted = committed.map(norm)
        let normTarget = target.map(norm)

        // 1. Exact common-word prefix match
        var prefixLen = 0
        let minLen = min(normCommitted.count, normTarget.count)
        while prefixLen < minLen && normCommitted[prefixLen] == normTarget[prefixLen] {
            prefixLen += 1
        }
        if prefixLen == normCommitted.count {
            let newWords = Array(target[prefixLen...])
            return (newWords, target)
        }

        // 2. Contraction / expansion rewrite: anchor on last 2 committed words (or last 1 word) inside `target`
        let searchMin = max(0, normCommitted.count - 4)
        if normCommitted.count >= 2 {
            let a1 = normCommitted[normCommitted.count - 2]
            let a2 = normCommitted[normCommitted.count - 1]
            if normTarget.count >= 2 {
                var bestEnd: Int?
                var bestDist = Int.max
                for i in searchMin..<(normTarget.count - 1) {
                    if normTarget[i] == a1 && normTarget[i + 1] == a2 {
                        let endIdx = i + 2
                        let dist = abs(endIdx - normCommitted.count)
                        if dist < bestDist {
                            bestDist = dist
                            bestEnd = endIdx
                        }
                    }
                }
                if let endIdx = bestEnd {
                    let newWords = Array(target[endIdx...])
                    return (newWords, newWords.isEmpty ? committed : target)
                }
            }
        }
        if let lastWord = normCommitted.last, !lastWord.isEmpty {
            let singleSearchMin = max(0, normCommitted.count - 3)
            var bestEnd: Int?
            var bestDist = Int.max
            for i in singleSearchMin..<normTarget.count where normTarget[i] == lastWord {
                let endIdx = i + 1
                let dist = abs(endIdx - normCommitted.count)
                if dist < bestDist {
                    bestDist = dist
                    bestEnd = endIdx
                }
            }
            if let endIdx = bestEnd {
                let newWords = Array(target[endIdx...])
                return (newWords, newWords.isEmpty ? committed : target)
            }
        }

        // 3. Fallback: emit only words strictly past `committed.count`
        guard target.count > committed.count else { return ([], committed) }
        let newWords = Array(target[committed.count...])
        return (newWords, target)
    }

    /// Streams newly finalized words directly to `onLiveDictationDelta` while holding back the
    /// currently-mutating final partial word (flushed cleanly on `isFinal` / EOS) to avoid typos.
    private func processLiveDictationPartial(_ cmd: String, isFinal: Bool) {
        guard let match = Self.parseLiveDictation(from: cmd) else { return }

        // Require explicit wake-word, manual trigger, OR an explicit target box ("type in the chat ...")
        // so casual open-mic chatter ("type of thing") never starts typing randomly!
        guard capturedViaWakeWord || capturedViaManualTrigger || match.targetBox != nil else { return }
        let words = match.body.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return }

        if !isLiveDictating {
            // Wait for at least 2 words (or final) before committing to live dictation stream
            guard words.count >= 2 || isFinal else { return }
            let accepted = onLiveDictationStart?(match.targetBox) ?? false
            if !accepted {
                liveDictationDeclined = true
                return
            }
            isLiveDictating = true
            liveDictatedWords = []
            liveDictationPrefixTyped = false
            AppState.shared.phase = .acting
            StatusPillController.shared.syncNow(appState: AppState.shared)
        }

        // Hold back the final word while still mid-speech so revisions never corrupt text —
        // UNLESS Earlybird-29M already locked the final word with >= 92% probability (−90 ms live typing!).
        let earlybirdFinalConfident: Bool
        if usingEarlybird, let lastW = latestEarlybirdUpdate?.words.last {
            earlybirdFinalConfident = (lastW.confidence >= 0.96 && lastW.text.count >= 3)
        } else {
            earlybirdFinalConfident = false
        }
        let commitLimit = (isFinal || earlybirdFinalConfident) ? words.count : max(0, words.count - 1)
        let diff = Self.liveDictationSuffixWords(committed: liveDictatedWords, updated: words, commitLimit: commitLimit)
        guard !diff.newWords.isEmpty else { return }

        let chunk = (liveDictationPrefixTyped ? " " : "") + diff.newWords.joined(separator: " ")
        liveDictatedWords = diff.nextCommitted
        liveDictationPrefixTyped = true
        onLiveDictationDelta?(chunk)
    }

    private func activateCommandCapture(
        initialCommand: String,
        asSteering: Bool,
        viaWakeWord: Bool,
        manualTrigger: Bool = false,
        baseline: String
    ) {
        captureSpeechStart = lastVoiceOnsetUptime ?? ProcessInfo.processInfo.systemUptime
        isCommandActive = true
        // Never let passive open-session capture cancel an in-flight Parakeet/OpenAI/Earlybird refinement!
        if viaWakeWord || manualTrigger || asSteering {
            cloudRefineTask?.cancel()
            cloudRefineTask = nil
            activeCloudRefineID = UUID()
            isCommittingCommand = false
        }
        isSteeringCapture = asSteering
        capturedViaWakeWord = viaWakeWord
        capturedViaManualTrigger = manualTrigger
        wakeWordNeedsProof = viaWakeWord && isSpeechHeldForMedia()
        wakeHeardCursor = requestBox.currentWriteCursor()
        lastAcousticSilenceMs = 0
        invalidateFinalPass()
        utteranceWakeCut = nil
        // Speech that began within moments of the last commit, before its task did anything irreversible, may be
        // the rest of that command ("Reply to Mohammed and say thanks, [pause] that works for me"). Saying the wake
        // word again, a hotkey or push-to-talk starts something new instead.
        captureContinuesLastCommand = !manualTrigger && !viaWakeWord
            && speechContinuesLastCommand(onsetUptime: lastVoiceOnsetUptime ?? ProcessInfo.processInfo.systemUptime)
        cancelPendingBareWake()
        hasFiredSpeculativeTarget = false
        hasFiredSpeculativeDraft = false
        hasFiredPerceptionWarmup = false
        hasSentEndAudioFlush = false
        resetSmartTurnPauseState(clearAudio: false)
        isLiveDictating = false
        liveDictationDeclined = false
        liveDictatedWords = []
        liveDictationPrefixTyped = false
        liveScrolledStepCount = 0
        isLiveScrollingPure = false
        scrollFlowAtCapture = (lastLiveScrollDirection, isInScrollFlow)
        baselineTextBeforeCapture = baseline
        latestCommandText = initialCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        lastNormalizedCommand = Self.normalizeForTimerComparison(latestCommandText)
        lastCommandChangedAt = CFAbsoluteTimeGetCurrent()

        // Scale audio ring-buffer pre-roll by how many words SpeechAnalyzer already accumulated so Parakeet/OpenAI
        // NEVER clip off the beginning of a sentence ("Open YouTube and find the best video..." -> "on the iPhone 18")!
        let initialWordCount = latestCommandText.split(whereSeparator: { $0.isWhitespace }).count
        let preRoll: Double = initialWordCount == 0
            ? 1.5
            : min(10.0, max(2.2, Double(initialWordCount) * 0.45 + 1.8))
        // While something plays (or has just been talking), the audio before the user's own words is not theirs.
        let isPlaying = MediaPlaybackMonitor.shared.isPlaying || transcriptHasHeldWords
        requestBox.markCommandStart(
            preRollSeconds: preRoll,
            reaching: !isPlaying || manualTrigger ? .speechOrPreRoll : (viaWakeWord ? .preRollOnly : .speechOnly)
        )
        let mayAct = mayActOnLiveWords
        syncDormantWakeBias()

        // Zero-cost TLS 1.3 pre-warming / Parakeet ANE warm-load the instant the user starts talking!
        if mayAct {
            onSpeechOnset?()
            startLivePreview()
        }

        if mayAct, !asSteering, !latestCommandText.isEmpty {
            processLiveDictationPartial(latestCommandText, isFinal: false)
            if !isLiveDictating && !requiresVerificationBeforeLiveActions {
                processLiveScrollPartial(latestCommandText, fullText: baseline.isEmpty ? latestCommandText : baseline)
            }
            if !isLiveDictating && !isLiveScrollingPure, !requiresVerificationBeforeLiveActions,
               Self.isEarlybirdConfidentForSpeculativePreOpen(latestEarlybirdUpdate),
               let target = Self.extractSpeculativeTarget(from: latestCommandText) {
                hasFiredSpeculativeTarget = true
                onSpeculativeTarget?(target)
            }
        }

        // Only play wake chime when explicitly awakened and waiting for a command ("Jarvis" alone or manual trigger)
        if initialCommand.isEmpty && (viaWakeWord || manualTrigger) {
            SoundCuePlayer.shared.play(.wake)
        }

        // Show the status orb INSTANTLY (0ms delay) on explicit wake or manual trigger, and on
        // open-session partials that already read as addressed to Benson, while keeping side chatter silent.
        if !asSteering {
            if viaWakeWord || manualTrigger {
                if viaWakeWord { AppState.shared.dismissReply() }
                AppState.shared.phase = .listening
                StatusPillController.shared.syncNow(appState: AppState.shared)
            } else if mayAct,
                      !latestCommandText.isEmpty,
                      !requiresVerificationBeforeLiveActions,
                      AppState.shared.phase == .sleeping,
                      !JarvisOrchestrator.shared.hasRunningTask,
                      !Self.isTrivialOpenSessionNoise(latestCommandText, wakeWord: AppState.shared.wakeWord),
                      OpenMicAddressee.shouldShowListeningOrb(latestCommandText) {
                AppState.shared.phase = .listening
                StatusPillController.shared.syncNow(appState: AppState.shared)
            }
        }

        let waitMs: UInt64 = latestCommandText.isEmpty
            ? UInt64(max(500, VoiceLexicon.active.endpoint.emptyWakeListenMs))
            : Self.recommendedSilenceMs(for: latestCommandText)
        resetSilenceCommitTimer(ms: waitMs)
    }

    private func resetSilenceCommitTimer(ms: UInt64) {
        silenceTimer?.cancel()
        let gen = sessionGeneration
        silenceTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: ms * 1_000_000)
            guard !Task.isCancelled, let self, self.isCommandActive, self.sessionGeneration == gen else { return }
            self.commitCommand()
        }
    }

    private func dispatchFinalText(
        _ text: String,
        openSession: Bool,
        pttMode: PushToTalkMode?,
        sttBackend: String = "live",
        screenEntities: [String] = []
    ) {
        LiveCaptionState.shared.clear()
        let pending = pendingCommitWindow
        pendingCommitWindow = nil
        if pttMode == .smartDictation {
            StageTimingRecorder.shared.discardActiveTurn()
            let cleaned = SmartDictationCleaner.clean(text)
            if !JarvisOrchestrator.shared.hasRunningTask {
                AppState.shared.phase = .sleeping
                AppState.shared.liveStatusText = ""
            }
            guard !cleaned.isEmpty else { return }
            AppState.shared.appendLog("STT (Smart Dictation): \(cleaned)")
            self.onSmartDictationReady?(cleaned)
            return
        }
        // What the page already did while the words came in is not done again.
        let scrolled = committedLiveScroll
        committedLiveScroll.done = 0
        let left = LiveScrollRemainder.of(text, done: scrolled.done, lastDirection: scrolled.direction, inScrollFlow: scrolled.isOn)
        if scrolled.done > 0 {
            for step in left.scrolls { liveScroll(step) }
            guard let command = left.command else {
                AppState.shared.appendLog("Live scrolled ($0): \(text)")
                StageTimingRecorder.shared.discardActiveTurn()
                resetPhaseToSleepingIfIdle()
                return
            }
            if command != text { AppState.shared.appendLog("Scrolled while listening, left to do: \(command)") }
        }
        let text = left.command ?? text
        // Pillar 5.3: Fast (<2 ms) deterministic post-ASR screen-entity snapping (works for Earlybird AND Parakeet v2/v3!)
        // "Open <name>" keeps the words as heard: `NameMatcher` compares them with everything that exists.
        let effectiveText: String
        if !screenEntities.isEmpty, Tier0Phrases.namedTarget(fromCommand: text) == nil {
            let snapped = ScreenEntitySnapper.snap(text, entities: screenEntities)
            if snapped.didSnap {
                let desc = snapped.replacements.map { "\"\($0.from)\" -> \"\($0.to)\"" }.joined(separator: ", ")
                AppState.shared.appendLog("ASR entity snap: \(desc)")
            }
            effectiveText = snapped.text
        } else {
            effectiveText = text
        }
        // Local "was that meant for me" check: open-mic speech that never used the wake word and
        // reads as conversation with someone else is dropped here, with no cloud key involved.
        if openSession, Self.shouldDropOpenMicCommand(effectiveText, filterEnabled: AppState.shared.useLocalAddresseeFilter) {
            AppState.shared.appendLog("Open mic: ignored side conversation (say \"\(AppState.shared.wakeWord)\" to address Benson)")
            StageTimingRecorder.shared.discardActiveTurn()
            resetPhaseToSleepingIfIdle()
            return
        }
        StageTimingRecorder.shared.mark(
            .sttDone,
            backend: sttBackend,
            wordCount: effectiveText.split(whereSeparator: { $0.isWhitespace }).count
        )
        StageTimingRecorder.shared.mark(.dispatch)
        AppState.shared.noteHeardCommand(effectiveText)
        ShortAnswerWindow.close()
        lastOwnCommandHandedOffAt = CFAbsoluteTimeGetCurrent()
        let taskBefore = JarvisOrchestrator.shared.runningTaskID
        JarvisOrchestrator.shared.noteScrolledWhileSpeaking(left.alreadyScrolled, stillMoving: scrolled.done > 0)
        self.onCommandReady?(effectiveText, openSession)
        JarvisOrchestrator.shared.noteScrolledWhileSpeaking(0, stillMoving: false)
        // The command started a task: speech that resumes right after it may still join it.
        if let pending, let taskID = JarvisOrchestrator.shared.runningTaskID, taskID != taskBefore {
            lastCommittedCommand = CommittedCommand(
                text: effectiveText,
                taskID: taskID,
                committedUptime: lastCommitUptime,
                windowStart: pending.windowStart,
                viaWakeWord: pending.viaWakeWord,
                fromOpenSession: pending.fromOpenSession,
                liveScrolls: scrolled.done
            )
        } else if pending != nil {
            lastCommittedCommand = nil
        }
    }

    /// Pure decision for the open-mic command filter (answers to Benson's own question always pass).
    nonisolated static func shouldDropOpenMicCommand(
        _ text: String,
        filterEnabled: Bool,
        answerWindowOpen: Bool = ShortAnswerWindow.isOpenNow
    ) -> Bool {
        guard filterEnabled else { return false }
        if answerWindowOpen && ShortAnswerWindow.isShortAnswer(text) { return false }
        return OpenMicAddressee.assess(text) == .sideChatter
    }

    /// Mid-task steering from the open mic must read as addressed to Benson, because a stray
    /// sentence from someone else would otherwise halt the running job.
    private func deliverSteeringNote(_ note: String, fromOpenSession: Bool, screenEntities: [String] = []) {
        LiveCaptionState.shared.clear()
        let effectiveNote: String = {
            guard !screenEntities.isEmpty else { return note }
            let snapped = ScreenEntitySnapper.snap(note, entities: screenEntities)
            if snapped.didSnap {
                let desc = snapped.replacements.map { "\"\($0.from)\" -> \"\($0.to)\"" }.joined(separator: ", ")
                AppState.shared.appendLog("ASR steer entity snap: \(desc)")
            }
            return snapped.text
        }()
        let sinceOwnCommand: Double? = lastOwnCommandHandedOffAt > 0
            ? CFAbsoluteTimeGetCurrent() - lastOwnCommandHandedOffAt
            : nil
        if fromOpenSession, AppState.shared.useLocalAddresseeFilter,
           !OpenMicAddressee.allowsSteering(effectiveNote, secondsSinceOwnCommand: sinceOwnCommand) {
            AppState.shared.appendLog("Mid-task: ignored speech not addressed to Benson (say \"\(AppState.shared.wakeWord)\" to steer)")
            JarvisOrchestrator.shared.voiceHoldHeardNothingForBenson()
            return
        }
        lastOwnCommandHandedOffAt = CFAbsoluteTimeGetCurrent()
        AppState.shared.noteHeardCommand(effectiveNote)
        onSteeringNote?(effectiveNote, fromOpenSession)
    }

    /// When the user's last command or accepted steering note was handed to the orchestrator.
    private var lastOwnCommandHandedOffAt: CFAbsoluteTime = 0

    private func resetPhaseToSleepingIfIdle() {
        LiveCaptionState.shared.clear()
        StageTimingRecorder.shared.discardActiveTurn()
        if !JarvisOrchestrator.shared.hasRunningTask &&
           (AppState.shared.phase == .listening || AppState.shared.phase == .thinking) {
            AppState.shared.phase = .sleeping
            AppState.shared.liveStatusText = ""
        }
    }

    private func currentSafeFrontmostApp() -> (name: String, bundleID: String, pid: pid_t)? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let name = front.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        guard !name.isEmpty, !PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) else {
            return nil
        }
        let state = AppState.shared
        if state.enablePrivacyShield,
           PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bundleID, userExcludedApps: state.excludedAppNameSet()) {
            return nil
        }
        return (name, bundleID, front.processIdentifier)
    }

    private func currentSafeFrontmostAppName() -> String? {
        currentSafeFrontmostApp()?.name
    }

    private func currentSTTContext(wakeWord: String) -> (
        memorySnippet: String?,
        frontmostApp: String?,
        windowTitle: String?,
        extraTerms: [String],
        appleTerms: [String],
        screenEntities: [String]
    ) {
        let memory = JarvisMemoryStore.shared.loadPromptSnippet()
        let front = currentSafeFrontmostApp()
        let app = front?.name
        let state = AppState.shared
        let isPrivacyBlockedFront: Bool = {
            guard let info = front else { return true }
            let excluded = state.enablePrivacyShield ? state.excludedAppNameSet() : Set<String>()
            return PrivacyAppPolicy.isPrivacyBlocked(appName: info.name, bundleID: info.bundleID, userExcludedApps: excluded)
        }()
        let windowTitle: String? = front.flatMap { info in
            guard !isPrivacyBlockedFront else { return nil }
            let raw = AccessibilityEngine.shared.focusedWindowHint(for: info.pid)?
                .title
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw?.isEmpty == false) ? raw : nil
        }
        let extraTerms = ParakeetLocalSTT.extractWindowTitleTerms(from: windowTitle, maxTerms: 10)
        // Names Apple's speech recognition should expect when it transcribes a command in another language.
        let appleTerms = Self.contextualStrings(for: wakeWord) + extraTerms + [app].compactMap { $0 }
        // Visible control labels, the window title and memory names, for snapping a misheard name in the final
        // transcript onto what is on screen (`ScreenEntitySnapper`). The speech engines' own vocabulary is unchanged.
        let visibleAXTitles: [String] = isPrivacyBlockedFront
            ? []
            : AccessibilityEngine.shared.cachedNodes().map { $0.title }
        let screenEntities = ScreenEntitySnapper.extractEntities(
            axTitles: visibleAXTitles,
            windowTitle: windowTitle,
            tabTitles: [],
            memorySnippet: memory,
            maxEntities: 240
        )
        return (memory, app, windowTitle, extraTerms, appleTerms, screenEntities)
    }

    private func awaitSpeakerAcceptance(
        _ task: Task<(accepted: Bool, score: Float?), Never>?,
        finalText: String,
        wakeWord: String,
        fromOpenSession: Bool
    ) async -> Bool {
        let isStop = Self.isExplicitStopIntent(finalText, wakeWord: wakeWord)
        if isStop { task?.cancel() }
        let check = await (isStop ? nil : task)?.value
        guard !Task.isCancelled else { return false }
        return passesVoiceGate(finalText, speaker: .from(check), fromOpenSession: fromOpenSession, isStop: isStop)
    }

    /// Asks `OwnerVoiceGate` about a finished utterance and says in the log why one was ignored.
    private func passesVoiceGate(
        _ text: String, speaker: OwnerVoiceGate.Speaker, fromOpenSession: Bool, isStop: Bool
    ) -> Bool {
        let decision = OwnerVoiceGate.decide(
            text,
            speaker: speaker,
            address: fromOpenSession ? .openMic : .name,
            moment: JarvisOrchestrator.shared.hasRunningTask ? .working : (ShortAnswerWindow.isOpenNow ? .answering : .idle),
            isStop: isStop,
            secondsSinceOwnCommand: lastOwnCommandHandedOffAt > 0 ? CFAbsoluteTimeGetCurrent() - lastOwnCommandHandedOffAt : nil
        )
        guard case .ignore(let why) = decision else { return true }
        AppState.shared.appendLog("Ignored: \(why)")
        return false
    }

    private func commitCommand() {
        silenceTimer?.cancel()
        silenceTimer = nil
        // What is heard right after this is the command's own tail, never the start of a voice hold
        // (`VoiceHoldPolicy.commandTailMs`); the speech that made this command can no longer start one.
        lastCommitUptime = ProcessInfo.processInfo.systemUptime
        pendingVoiceOnset = nil
        let heldForMedia = isCaptureHeldForMedia
        resetSmartTurnPauseState(clearAudio: true)
        isCommandActive = false
        let steering = isSteeringCapture
        let wasLiveDictating = isLiveDictating
        let wasPureLiveScroll = isLiveScrollingPure && liveScrolledStepCount > 0
        committedLiveScroll = (liveScrolledStepCount, scrollFlowAtCapture.direction, scrollFlowAtCapture.isOn)
        let wasPTT = capturedViaPushToTalk
        let wasManual = capturedViaManualTrigger
        let activePTTMode: PushToTalkMode? = wasPTT ? pttModeAtCapture : nil
        capturedViaPushToTalk = false
        let fromOpenSession = !capturedViaWakeWord && !wasManual && !wasPTT && AppState.shared.isSessionAwake
        isSteeringCapture = false
        let cmd = latestCommandText.trimmingCharacters(in: .whitespacesAndNewlines)
        latestCommandText = ""
        // Stage timings measure from the moment speech actually ended, so the endpoint wait is included.
        let silenceAtCommitMs: Int = {
            if wasPTT { return 0 }
            if lastAcousticSilenceMs > 0 { return lastAcousticSilenceMs }
            guard lastCommandChangedAt > 0 else { return 0 }
            return min(4_000, max(0, Int((CFAbsoluteTimeGetCurrent() - lastCommandChangedAt) * 1000.0)))
        }()
        lastAcousticSilenceMs = 0
        cancelPendingBareWake()

        // Capture audio & Earlybird state BEFORE resetting the recognition session.
        let wasWakeCaptured = capturedViaWakeWord
        let needsWakeProof = wakeWordNeedsProof && wasWakeCaptured
        let wakeHeardAt = Int(wakeHeardCursor - requestBox.currentCommandStartCursor())
        let capturedBaseline = baselineTextBeforeCapture
        let usedEarlybird = usingEarlybird
        let cachedEarlybirdUpdate = latestEarlybirdUpdate
        let needsGeminiAudio = fromOpenSession && AppState.shared.hasGeminiDecisionKey
        let speakerReady = SpeakerVerifierController.shared.isReadyForVerification
        let allowEarlybirdEmptyPTT = usedEarlybird && wasPTT
        let wantsAudio = !wasLiveDictating && (!cmd.isEmpty || allowEarlybirdEmptyPTT)
        // Voice ID and the Gemini triage hear the processed audio; the speech engines the unprocessed audio of the
        // whole utterance, from its pre-roll to now.
        let pcmSnapshot = (wantsAudio && (needsGeminiAudio || speakerReady)) ? requestBox.snapshotCommandAudio() : []
        let windowStart = requestBox.currentCommandStartCursor()
        let recognitionWindow = wantsAudio ? requestBox.snapshotRecognitionAudio() : []
        // Speech that began right after the previous command, while it may still take a continuation.
        let continuationOf = captureContinuesLastCommand ? lastCommittedCommand : nil
        captureContinuesLastCommand = false
        if !heldForMedia { requestBox.markCommandCommitted() }
        stopLivePreview()
        let sttCtx = currentSTTContext(wakeWord: AppState.shared.wakeWord)
        let wavForDecision: Data? = (needsGeminiAudio && pcmSnapshot.count >= 3_200)
            ? TranscriptHelpers.wrapPCM16kMonoInWAV(Array(pcmSnapshot.suffix(160_000)))
            : nil

        // Helper to reset recognition session safely (synchronous O(1) on Earlybird / macOS 26 SpeechAnalyzer; generation-guarded on legacy)
        func resetSessionSafely() {
            if usingEarlybird || usingModernAnalyzer {
                beginRecognitionSession()
            } else {
                let expectedGen = sessionGeneration
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == expectedGen, !self.isCommandActive else { return }
                    self.beginRecognitionSession()
                }
            }
        }

        // If instant live-partial scrolling already handled this entire utterance, finish at 0ms ($0, no Parakeet/LLM)!
        if wasPureLiveScroll {
            finishLiveScroll(cmd, with: takeFinalPassForCommit(windowSamplesNow: recognitionWindow.count), openSession: fromOpenSession)
            if !JarvisOrchestrator.shared.hasRunningTask && AppState.shared.phase == .listening {
                AppState.shared.phase = .sleeping
            }
            AppState.shared.appendLog("Live scrolled ($0): \(cmd)")
            if AppState.shared.isSessionAwake {
                resetOpenSessionIdleTimer()
            }
            resetSessionSafely()
            return
        }

        // If live streaming dictation handled this utterance, flush the final held word and finish ($0, 0ms LLM!)
        if wasLiveDictating {
            invalidateFinalPass()
            if let match = Self.parseLiveDictation(from: cmd) {
                let words = match.body.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                let diff = Self.liveDictationSuffixWords(committed: liveDictatedWords, updated: words, commitLimit: words.count)
                if !diff.newWords.isEmpty {
                    let chunk = (liveDictationPrefixTyped ? " " : "") + diff.newWords.joined(separator: " ")
                    liveDictatedWords = diff.nextCommitted
                    onLiveDictationDelta?(chunk)
                }
            }
            onLiveDictationEnd?()
            isLiveDictating = false
            liveDictatedWords = []
            if !JarvisOrchestrator.shared.hasRunningTask {
                AppState.shared.phase = .sleeping
            }
            AppState.shared.appendLog("Live dictated ($0): \(cmd)")
            if AppState.shared.isSessionAwake {
                resetOpenSessionIdleTimer()
            }
            resetSessionSafely()
            return
        }

        guard !cmd.isEmpty || allowEarlybirdEmptyPTT else {
            invalidateFinalPass()
            committedLiveScroll.done = 0
            // NEVER overwrite `.thinking`/`.acting`/`.confirming` of a running task when an idle/empty capture expires!
            if !steering && AppState.shared.phase == .listening && !JarvisOrchestrator.shared.hasRunningTask {
                AppState.shared.phase = .sleeping
                AppState.shared.liveStatusText = ""
            }
            resetSessionSafely()
            return
        }

        // Instant 0ms dormant sleep ("sleep", "go to sleep", "stop listening", "go dormant") — never waits on STT or LLM!
        if !steering && Self.isDirectSleepCommand(cmd, wakeWord: AppState.shared.wakeWord) {
            invalidateFinalPass()
            lastLiveScrollDirection = nil
            lastLiveScrollAt = 0
            onSleepListening?()
            resetSessionSafely()
            return
        }

        // Speech that may be what the speakers play: only a local command gets any further, and nothing it says keeps
        // the open mic open.
        if heldForMedia {
            if hasFiredSpeculativeDraft { onSpeculativeDraftCancelled?() }
            commitHeldSpeech(liveText: steering ? "" : cmd, window: recognitionWindow, windowStart: windowStart,
                             voiceIDAudio: pcmSnapshot)
            resetPhaseToSleepingIfIdle()
            syncDormantWakeBias()
            return
        }

        if AppState.shared.isSessionAwake {
            resetOpenSessionIdleTimer()
        }

        let wakeWord = AppState.shared.wakeWord

        // Speech that resumed right after the previous command, before anything irreversible ran for it: the two
        // are one command. The joined audio is heard again and the command restarts with all of it.
        if let previous = continuationOf,
           !wasPTT,
           !(fromOpenSession && Self.isTrivialOpenSessionNoise(cmd, wakeWord: wakeWord)),
           speakerReady || OwnerVoiceGate.continues(previous.text, speaker: .unknown),
           JarvisOrchestrator.shared.canMergeContinuation(taskID: previous.taskID) {
            invalidateFinalPass()
            commitContinuation(of: previous, liveTail: cmd, voiceIDAudio: pcmSnapshot, appleTerms: sttCtx.appleTerms, screenEntities: sttCtx.screenEntities)
            if usedEarlybird { beginRecognitionSession() }
            return
        }

        if !steering {
            let timingSource = wasPTT ? "ptt" : (wasManual ? "manual" : (wasWakeCaptured ? "wake" : "open"))
            StageTimingRecorder.shared.beginTurn(
                source: timingSource,
                wordCount: cmd.split(whereSeparator: { $0.isWhitespace }).count,
                silenceMsAlreadyElapsed: silenceAtCommitMs
            )
            StageTimingRecorder.shared.mark(.commit)
        }

        // Reset modern SpeechAnalyzer buffer BEFORE dispatching so stale utterance tails never leak into the next turn
        // (Earlybird resets right after `finishCurrentUtterance()` drains any final < 80 ms tail!)
        if usingModernAnalyzer {
            beginRecognitionSession()
        }

        let speakerDeviceUID = (speakerReady && !pcmSnapshot.isEmpty)
            ? SpeakerVerifierController.currentDefaultInputDeviceUID()
            : "default"
        // Once Voice ID is enrolled, every open-mic utterance that can be embedded is verified,
        // short ones included. Push-to-talk and manual triggers are physical, and anyone may say "stop".
        let shouldVerifySpeaker = speakerReady
            && !pcmSnapshot.isEmpty
            && SpeakerVerifierController.shouldEnforceOpenMic(
                clipSeconds: Double(pcmSnapshot.count) / 16_000.0,
                isPTT: wasPTT,
                isManual: wasManual,
                isStop: Self.isExplicitStopIntent(cmd, wakeWord: wakeWord)
            )
        let speakerVerifyTask: Task<(accepted: Bool, score: Float?), Never>? = shouldVerifySpeaker
            ? Task { await SpeakerVerifierController.shared.verify(pcm16k: pcmSnapshot, deviceID: speakerDeviceUID) }
            : nil
        let adaptSpeakerIfEligible: @MainActor () -> Void = {
            guard (wasPTT || wasManual), speakerReady, pcmSnapshot.count >= 19_200 else { return }
            let adaptPCM = pcmSnapshot
            let adaptDevice = speakerDeviceUID
            let verifier = SpeakerVerifierController.shared
            Task.detached(priority: .utility) {
                await verifier.adaptFromVerifiedUtterance(pcm16k: adaptPCM, deviceID: adaptDevice)
            }
        }
        let languageCode = SpeechLanguagePlan.current.languageCode
        // Earlybird's own confidence, the hybrid's measure when no local engine can run.
        let cachedMinConf = cachedEarlybirdUpdate?.minCommandWordConfidence(
            wakeWord: wakeWord,
            capturedViaWakeWord: wasWakeCaptured
        )
        let liveLabel = usedEarlybird ? "Earlybird" : "Apple live"
        let unavailablePass = LocalCommandPass.unavailable(windowSamples: recognitionWindow.count, audio: recognitionWindow)

        if steering {
            if usedEarlybird { beginRecognitionSession() }
            if fromOpenSession && Self.isTrivialOpenSessionNoise(cmd, wakeWord: wakeWord) {
                invalidateFinalPass()
                speakerVerifyTask?.cancel()
                JarvisOrchestrator.shared.voiceHoldHeardNothingForBenson()
                if !usingModernAnalyzer && !usedEarlybird { resetSessionSafely() }
                return
            }
            // The whole steering utterance is always heard again on this Mac (and in the cloud when chosen).
            let localTask = localPassTask(
                window: recognitionWindow,
                windowStart: windowStart,
                viaWakeWord: wasWakeCaptured,
                wakeWord: wakeWord,
                appleTerms: sttCtx.appleTerms
            )
            steeringRefineTask?.cancel()
            steeringRefineTask = Task { @MainActor [weak self] in
                defer { speakerVerifyTask?.cancel() }
                guard let self else { return }
                var local = await localTask?.value ?? unavailablePass
                if needsWakeProof {
                    guard let proven = await self.withProvenWakeWord(local, window: recognitionWindow, heardAt: wakeHeardAt, wakeWord: wakeWord) else {
                        self.logHeldSpeech()
                        JarvisOrchestrator.shared.voiceHoldHeardNothingForBenson()
                        return
                    }
                    local = proven
                }
                let final = await CommandTranscriber.finalize(
                    local: local,
                    fallbackText: cmd,
                    fallbackLabel: liveLabel,
                    fallbackConfidence: cachedMinConf,
                    wakeWord: wakeWord,
                    viaWakeWord: wasWakeCaptured,
                    languageCode: languageCode
                )
                guard !Task.isCancelled else { return }
                if final.isSilence {
                    AppState.shared.appendLog("STT (steer · \(final.label) \(final.latencyMs)ms): empty/silence — dropped")
                    return
                }
                let finalNote = final.text.isEmpty ? cmd : final.text
                if fromOpenSession && Self.isTrivialOpenSessionNoise(finalNote, wakeWord: wakeWord) {
                    return
                }
                guard await self.awaitSpeakerAcceptance(speakerVerifyTask, finalText: finalNote, wakeWord: wakeWord, fromOpenSession: fromOpenSession),
                      !Task.isCancelled else {
                    JarvisOrchestrator.shared.voiceHoldHeardNothingForBenson()
                    return
                }
                AppState.shared.appendLog("STT (steer · \(final.label) \(final.latencyMs)ms): \(finalNote)")
                self.lastCommittedWAVData = wavForDecision
                adaptSpeakerIfEligible()
                self.deliverSteeringNote(finalNote, fromOpenSession: fromOpenSession, screenEntities: sttCtx.screenEntities)
            }
        } else if usedEarlybird {
            // Earlybird heard the wake word and showed the live preview; the command itself is always heard again
            // on this Mac by the voice pack (or Apple's recognizer), whole, and in the cloud when chosen.
            // Early open-mic filler gate BEFORE perception warmup or any transcription.
            let isTentativeOpenNoise = fromOpenSession
                && !allowEarlybirdEmptyPTT
                && Self.isTrivialOpenSessionNoise(cmd, wakeWord: wakeWord)
            if isTentativeOpenNoise && (cachedMinConf ?? 0) >= 0.90 {
                invalidateFinalPass()
                speakerVerifyTask?.cancel()
                StageTimingRecorder.shared.discardActiveTurn()
                beginRecognitionSession()
                resetPhaseToSleepingIfIdle()
                return
            }

            // Advance generation & mark `isCommittingCommand` synchronously BEFORE awaiting so trailing
            // Earlybird partials can NEVER re-enter capture or cancel/duplicate `cloudRefineTask`!
            isCommittingCommand = true
            sessionGeneration += 1
            EarlybirdLocalSTT.shared.suppressUpdatesForCurrentGeneration()
            if !fromOpenSession && !isTentativeOpenNoise && !hasFiredPerceptionWarmup && !needsWakeProof {
                hasFiredPerceptionWarmup = true
                onPerceptionWarmup?(cmd)
            }
            if !fromOpenSession {
                AppState.shared.phase = .thinking
                StatusPillController.shared.syncNow(appState: AppState.shared)
            }
            cloudRefineTask?.cancel()
            let refineID = UUID()
            activeCloudRefineID = refineID
            // Overlaps Earlybird's `finishCurrentUtterance()` tail flush, or was already running since the pause.
            let localTask: Task<LocalCommandPass, Never>? = isTentativeOpenNoise
                ? nil
                : localPassTask(
                    window: recognitionWindow,
                    windowStart: windowStart,
                    viaWakeWord: wasWakeCaptured,
                    wakeWord: wakeWord,
                    appleTerms: sttCtx.appleTerms
                )
            if isTentativeOpenNoise { invalidateFinalPass() }
            cloudRefineTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    localTask?.cancel()
                    speakerVerifyTask?.cancel()
                    if self.activeCloudRefineID == refineID {
                        self.cloudRefineTask = nil
                        self.isCommittingCommand = false
                    }
                }

                let finalUpdate = await EarlybirdLocalSTT.shared.finishCurrentUtterance() ?? cachedEarlybirdUpdate
                guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
                if !self.isCommandActive && self.usingEarlybird {
                    self.beginRecognitionSession()
                }

                let resolvedCmd: String
                if let fu = finalUpdate, !fu.text.isEmpty {
                    let extracted = Self.extractActiveCommand(
                        fullText: fu.text,
                        wakeWord: wakeWord,
                        capturedViaWakeWord: wasWakeCaptured,
                        baseline: capturedBaseline
                    )
                    resolvedCmd = extracted.isEmpty ? cmd : extracted
                } else {
                    resolvedCmd = cmd
                }

                let minConf = finalUpdate?.minCommandWordConfidence(
                    wakeWord: wakeWord,
                    capturedViaWakeWord: wasWakeCaptured
                ) ?? 0.0
                let confPct = Int((minConf * 100.0).rounded())

                // Re-check open-mic filler/loop gate after `finishCurrentUtterance()` before any transcription.
                if fromOpenSession && Self.isTrivialOpenSessionNoise(resolvedCmd, wakeWord: wakeWord) {
                    if self.activeCloudRefineID == refineID { self.isCommittingCommand = false }
                    self.resetPhaseToSleepingIfIdle()
                    return
                }
                if !self.hasFiredPerceptionWarmup && !resolvedCmd.isEmpty && !needsWakeProof {
                    self.hasFiredPerceptionWarmup = true
                    self.onPerceptionWarmup?(resolvedCmd)
                }

                if minConf >= 0.98 && Self.isDirectSleepCommand(resolvedCmd, wakeWord: wakeWord) {
                    if self.activeCloudRefineID == refineID { self.isCommittingCommand = false }
                    self.onSleepListening?()
                    return
                }

                // Open-mic speech that read as noise at first, but not after the flush: hear it now.
                let pendingLocal = localTask ?? self.localPassTask(
                    window: recognitionWindow,
                    windowStart: windowStart,
                    viaWakeWord: wasWakeCaptured,
                    wakeWord: wakeWord,
                    appleTerms: sttCtx.appleTerms
                )
                var local = await pendingLocal?.value ?? unavailablePass
                guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
                if needsWakeProof {
                    // Something was playing and only Earlybird heard "Benson" in it: it was not said to Benson.
                    let proven = await self.withProvenWakeWord(local, window: recognitionWindow, heardAt: wakeHeardAt, wakeWord: wakeWord)
                    guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
                    guard let proven else {
                        self.isCommittingCommand = false
                        self.logHeldSpeech()
                        self.resetPhaseToSleepingIfIdle()
                        return
                    }
                    local = proven
                }
                if needsWakeProof, !self.hasFiredPerceptionWarmup {
                    self.hasFiredPerceptionWarmup = true
                    self.onPerceptionWarmup?(resolvedCmd)
                }
                let final = await CommandTranscriber.finalize(
                    local: local,
                    fallbackText: resolvedCmd,
                    fallbackLabel: "Earlybird",
                    fallbackConfidence: finalUpdate == nil ? cachedMinConf : minConf,
                    wakeWord: wakeWord,
                    viaWakeWord: wasWakeCaptured,
                    languageCode: languageCode
                )
                guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }

                let chosenText: String
                if final.isSilence {
                    // The engines heard nothing. A confident four-word Earlybird whisper after the wake word or
                    // push-to-talk is still kept (soft speech the voice pack can miss).
                    let resolvedWordCount = resolvedCmd.split(whereSeparator: { $0.isWhitespace }).count
                    let allowWhisperEscape = (wasWakeCaptured || wasPTT) && resolvedWordCount >= 4 && minConf >= 0.90
                    guard allowWhisperEscape else {
                        self.isCommittingCommand = false
                        AppState.shared.appendLog("STT (\(final.label) \(final.latencyMs)ms): empty/silence — dropped")
                        self.resetPhaseToSleepingIfIdle()
                        return
                    }
                    AppState.shared.appendLog("STT (\(final.label) empty — kept Earlybird whisper \(confPct)%): \(resolvedCmd)")
                    chosenText = resolvedCmd
                } else {
                    chosenText = final.text
                    AppState.shared.appendLog("STT (\(final.label) \(final.latencyMs)ms): \(chosenText)")
                }
                guard !chosenText.isEmpty else {
                    self.isCommittingCommand = false
                    self.resetPhaseToSleepingIfIdle()
                    return
                }
                if !(await self.awaitSpeakerAcceptance(speakerVerifyTask, finalText: chosenText, wakeWord: wakeWord, fromOpenSession: fromOpenSession)) {
                    if self.activeCloudRefineID == refineID {
                        self.isCommittingCommand = false
                        self.resetPhaseToSleepingIfIdle()
                    }
                    return
                }
                guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
                self.isCommittingCommand = false
                if Self.isDirectSleepCommand(chosenText, wakeWord: wakeWord) {
                    self.onSleepListening?()
                    return
                }
                self.lastCommittedWAVData = wavForDecision
                adaptSpeakerIfEligible()
                self.notePendingCommit(windowStart: windowStart, viaWakeWord: wasWakeCaptured,
                                       fromOpenSession: fromOpenSession, isPTT: wasPTT)
                self.dispatchFinalText(
                    chosenText,
                    openSession: fromOpenSession,
                    pttMode: activePTTMode,
                    sttBackend: final.isSilence ? "Earlybird" : final.label,
                    screenEntities: sttCtx.screenEntities
                )
            }
        } else if !recognitionWindow.isEmpty,
                  canTranscribeCommandsLocally || AppState.shared.effectiveTranscriptionMode.sendsAudio {
            // Apple's live transcript (only when Earlybird is missing) is always heard again: by the voice pack, by
            // Apple's recognizer in a language the voice pack does not cover, and in the cloud when chosen.
            // Early open-mic filler gate BEFORE perception warmup or the transcription.
            if fromOpenSession && Self.isTrivialOpenSessionNoise(cmd, wakeWord: wakeWord) {
                invalidateFinalPass()
                speakerVerifyTask?.cancel()
                if !usingModernAnalyzer && !usedEarlybird { resetSessionSafely() }
                resetPhaseToSleepingIfIdle()
                return
            }
            // Overlap Turn-1 perception (AX + CDP + Screenshot) IN PARALLEL with the transcription!
            isCommittingCommand = true
            sessionGeneration += 1
            if !fromOpenSession, !hasFiredPerceptionWarmup {
                hasFiredPerceptionWarmup = true
                onPerceptionWarmup?(cmd)
            }
            if !fromOpenSession {
                AppState.shared.phase = .thinking
                StatusPillController.shared.syncNow(appState: AppState.shared)
            }
            cloudRefineTask?.cancel()
            let refineID = UUID()
            activeCloudRefineID = refineID
            let localTask = localPassTask(
                window: recognitionWindow,
                windowStart: windowStart,
                viaWakeWord: wasWakeCaptured,
                wakeWord: wakeWord,
                appleTerms: sttCtx.appleTerms
            )
            cloudRefineTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    speakerVerifyTask?.cancel()
                    if self.activeCloudRefineID == refineID {
                        self.cloudRefineTask = nil
                        self.isCommittingCommand = false
                    }
                }
                let local = await localTask?.value ?? unavailablePass
                guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
                let final = await CommandTranscriber.finalize(
                    local: local,
                    fallbackText: cmd,
                    fallbackLabel: liveLabel,
                    fallbackConfidence: nil,
                    wakeWord: wakeWord,
                    viaWakeWord: wasWakeCaptured,
                    languageCode: languageCode
                )
                guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
                if final.isSilence {
                    self.isCommittingCommand = false
                    AppState.shared.appendLog("STT (\(final.label) \(final.latencyMs)ms): empty/silence — dropped")
                    self.resetPhaseToSleepingIfIdle()
                    return
                }
                let finalCmd = final.text.isEmpty ? cmd : final.text
                AppState.shared.appendLog("STT (\(final.label) \(final.latencyMs)ms): \(finalCmd)")
                if !(await self.awaitSpeakerAcceptance(speakerVerifyTask, finalText: finalCmd, wakeWord: wakeWord, fromOpenSession: fromOpenSession)) {
                    if self.activeCloudRefineID == refineID {
                        self.isCommittingCommand = false
                        self.resetPhaseToSleepingIfIdle()
                    }
                    return
                }
                guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
                self.isCommittingCommand = false
                self.lastCommittedWAVData = wavForDecision
                adaptSpeakerIfEligible()
                self.notePendingCommit(windowStart: windowStart, viaWakeWord: wasWakeCaptured,
                                       fromOpenSession: fromOpenSession, isPTT: wasPTT)
                self.dispatchFinalText(
                    finalCmd,
                    openSession: fromOpenSession,
                    pttMode: activePTTMode,
                    sttBackend: final.label,
                    screenEntities: sttCtx.screenEntities
                )
            }
        } else if let verifyTask = speakerVerifyTask {
            invalidateFinalPass()
            isCommittingCommand = true
            sessionGeneration += 1
            if !fromOpenSession {
                AppState.shared.phase = .thinking
                StatusPillController.shared.syncNow(appState: AppState.shared)
            }
            cloudRefineTask?.cancel()
            let refineID = UUID()
            activeCloudRefineID = refineID
            cloudRefineTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    verifyTask.cancel()
                    if self.activeCloudRefineID == refineID {
                        self.cloudRefineTask = nil
                        self.isCommittingCommand = false
                    }
                }
                guard await self.awaitSpeakerAcceptance(verifyTask, finalText: cmd, wakeWord: wakeWord, fromOpenSession: fromOpenSession) else {
                    if self.activeCloudRefineID == refineID {
                        self.isCommittingCommand = false
                        self.resetPhaseToSleepingIfIdle()
                    }
                    return
                }
                guard !Task.isCancelled, self.activeCloudRefineID == refineID else { return }
                self.isCommittingCommand = false
                AppState.shared.appendLog("STT (cmd): \(cmd)")
                self.lastCommittedWAVData = wavForDecision
                adaptSpeakerIfEligible()
                self.dispatchFinalText(cmd, openSession: fromOpenSession, pttMode: activePTTMode, screenEntities: sttCtx.screenEntities)
            }
        } else if passesVoiceGate(
            cmd, speaker: .unknown, fromOpenSession: fromOpenSession, isStop: Self.isExplicitStopIntent(cmd, wakeWord: wakeWord)
        ) {
            invalidateFinalPass()
            AppState.shared.appendLog("STT (cmd): \(cmd)")
            lastCommittedWAVData = wavForDecision
            adaptSpeakerIfEligible()
            notePendingCommit(windowStart: windowStart, viaWakeWord: wasWakeCaptured,
                              fromOpenSession: fromOpenSession, isPTT: wasPTT)
            self.dispatchFinalText(cmd, openSession: fromOpenSession, pttMode: activePTTMode, screenEntities: sttCtx.screenEntities)
        } else {
            invalidateFinalPass()
            StageTimingRecorder.shared.discardActiveTurn()
            resetPhaseToSleepingIfIdle()
        }

        if !usingModernAnalyzer && !usedEarlybird {
            resetSessionSafely()
        }
    }

    // MARK: - Joining speech that resumes right after a commit

    /// About to hand a command over: `dispatchFinalText` remembers the task it starts, so speech that resumes within
    /// `continuationMergeWindowSeconds` can join it. Push-to-talk ends where the key is released, so it never does.
    private func notePendingCommit(windowStart: Int64, viaWakeWord: Bool, fromOpenSession: Bool, isPTT: Bool) {
        pendingCommitWindow = isPTT ? nil : (windowStart, viaWakeWord, fromOpenSession)
        if isPTT { lastCommittedCommand = nil }
    }

    /// True when speech that begins now still continues the command committed last: within the merge window of
    /// its commit, and the command's task has done nothing irreversible (`JarvisOrchestrator.canMergeContinuation`).
    private func speechContinuesLastCommand(onsetUptime: Double) -> Bool {
        guard let previous = lastCommittedCommand else { return false }
        let gap = onsetUptime - previous.committedUptime
        guard gap >= -0.05, gap <= Self.continuationMergeWindowSeconds else { return false }
        return JarvisOrchestrator.shared.canMergeContinuation(taskID: previous.taskID)
    }

    /// Hears the previous command and its continuation as one utterance (from the previous window's start to now),
    /// and restarts the command with the joined text if nothing irreversible ran meanwhile; otherwise the
    /// continuation goes to the running task as a steering note.
    private func commitContinuation(of previous: CommittedCommand, liveTail: String, voiceIDAudio: [Int16], appleTerms: [String], screenEntities: [String]) {
        let joinedWindow = requestBox.snapshotRecognitionAudio(from: previous.windowStart)
        let wakeWord = AppState.shared.wakeWord
        let languageCode = SpeechLanguagePlan.current.languageCode
        let localTask = localPassTask(
            window: joinedWindow,
            windowStart: previous.windowStart,
            viaWakeWord: previous.viaWakeWord,
            wakeWord: wakeWord,
            appleTerms: appleTerms
        )
        let fallback = "\(previous.text) \(liveTail)".trimmingCharacters(in: .whitespacesAndNewlines)
        let scrolls = previous.liveScrolls + committedLiveScroll.done
        committedLiveScroll.done = 0
        steeringRefineTask?.cancel()
        steeringRefineTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var check: (accepted: Bool, score: Float?)?
            if !voiceIDAudio.isEmpty {
                check = await SpeakerVerifierController.shared.verify(
                    pcm16k: voiceIDAudio, deviceID: SpeakerVerifierController.currentDefaultInputDeviceUID()
                )
            }
            guard !Task.isCancelled else { return }
            guard OwnerVoiceGate.continues(previous.text, speaker: .from(check)) else {
                AppState.shared.appendLog("Ignored: someone else spoke right after your command")
                return
            }
            let local = await localTask?.value ?? .unavailable(windowSamples: joinedWindow.count, audio: joinedWindow)
            let final = await CommandTranscriber.finalize(
                local: local,
                fallbackText: fallback,
                fallbackLabel: "Earlybird",
                fallbackConfidence: nil,
                wakeWord: wakeWord,
                viaWakeWord: previous.viaWakeWord,
                languageCode: languageCode
            )
            guard !Task.isCancelled else { return }
            let joined = final.isSilence || final.text.isEmpty ? fallback : final.text
            JarvisOrchestrator.shared.noteScrolledWhileSpeaking(scrolls, stillMoving: scrolls > 0)
            if let taskID = JarvisOrchestrator.shared.mergeContinuation(
                taskID: previous.taskID, into: joined, fromOpenSession: previous.fromOpenSession
            ) {
                AppState.shared.appendLog("STT (joined with the command before, \(final.label) \(final.latencyMs)ms): \(joined)")
                self.lastCommittedCommand = CommittedCommand(
                    text: joined,
                    taskID: taskID,
                    committedUptime: ProcessInfo.processInfo.systemUptime,
                    windowStart: previous.windowStart,
                    viaWakeWord: previous.viaWakeWord,
                    fromOpenSession: previous.fromOpenSession,
                    liveScrolls: scrolls
                )
            } else {
                JarvisOrchestrator.shared.noteScrolledWhileSpeaking(0, stillMoving: false)
                // Something ran in the meantime: the continuation steers the task instead.
                AppState.shared.appendLog("STT (steer): \(liveTail)")
                self.deliverSteeringNote(liveTail, fromOpenSession: previous.fromOpenSession, screenEntities: screenEntities)
            }
        }
    }

    private func shouldUseSpeculativeDraft() -> Bool {
        // The live transcript of speech in a language the voice pack does not cover is not the command.
        guard SpeechLanguagePlan.current.usesVoicePack else { return false }
        switch AppState.shared.sttMode {
        case .appleLocal:
            return !ParakeetLocalSTT.isModelDownloaded()
        case .earlybird, .parakeet:
            return !AppState.shared.isParakeetInstalled
        }
    }

    public nonisolated static func shouldSkipCloudRefine(for localCmd: String) -> Bool {
        if isDirectSleepCommand(localCmd) { return true }
        if ScreenRecorderEngine.parseCommand(localCmd) != nil { return true }
        if LocalWatcherManager.isCancelWatchersCommand(localCmd) { return true }
        if JarvisMemoryStore.parseVoiceCommand(localCmd) != nil { return true }
        if parseLiveScroll(from: localCmd, lastDirection: nil, inScrollFlow: false)?.isPureScroll == true {
            return true
        }
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = localCmd.lowercased().trimmingCharacters(in: trimChars)
        let trivialLocal: Set<String> = [
            "stop", "abort", "halt", "stop listening", "jarvis stop listening", "go to sleep", "sleep",
            "new session", "clear drawings", "clear screen", "copy", "copy that", "paste", "paste that",
            "undo", "undo that", "undo all of that", "rewind that", "undo what you just did", "undo everything",
            "redo", "redo that", "select all", "save", "save file",
            "new tab", "open new tab", "open a new tab", "open another tab",
            "new terminal tab", "open new terminal tab", "open a new terminal tab", "open another terminal tab",
            "open a new tab in terminal", "open a new terminal tab in the terminal",
            "new window", "open new window", "open a new window", "new terminal window", "open a new terminal window",
            "close tab", "close this tab", "next tab", "previous tab", "reopen tab", "reopen closed tab",
            "zoom in", "zoom out", "reset zoom", "refresh", "reload", "reload page", "go back", "go forward",
            "copy link", "copy url", "new incognito window", "new private window",
            "minimize window", "hide app", "hide window", "tile left", "tile right", "snap left", "snap right", "maximize window",
            "pause video", "resume video", "play video", "pause music", "resume music", "next track", "previous track",
            "skip forward", "rewind", "skip back", "go back 10 seconds", "skip 10 seconds",
            "full screen", "fullscreen", "go full screen", "exit full screen", "captions on", "captions off", "toggle captions",
            "scroll down", "scroll up", "page down", "page up", "volume up", "volume down", "mute", "mute audio", "unmute", "unmute audio",
            "brightness up", "brightness down", "toggle dark mode", "dark mode on", "dark mode off", "light mode", "take a screenshot",
            "voice off", "voice on", "voice system", "voice pico", "voice nano", "voice clear"
        ]
        if trivialLocal.contains(low) || DesktopCommand.matches(low) { return true }

        // Also skip Parakeet/OpenAI on crystal-clear single-step open/close commands where the live
        // transcript already matched a known app/site cleanly ("open YouTube", "close WhatsApp", "quit Safari").
        // The safe ones (open, switch, go to) also commit after `instantCommandMs` of silence; see `VoiceEndpointPolicy`.
        let navPrefixes = [
            "open up ", "open ", "go onto ", "go on ", "go to ", "head to ",
            "navigate to ", "take me to ", "switch to ", "pull up ", "bring up ",
            "launch ", "start ", "visit ", "close out of ", "close out ", "close ",
            "quit ", "exit ", "kill "
        ]
        for prefix in navPrefixes where low.hasPrefix(prefix) {
            var target = String(low.dropFirst(prefix.count)).trimmingCharacters(in: trimChars)
            for article in ["the ", "my "] where target.hasPrefix(article) {
                target = String(target.dropFirst(article.count)).trimmingCharacters(in: trimChars)
            }
            for suffix in [" app", " tab", " website", " site"] where target.hasSuffix(suffix) {
                target = String(target.dropLast(suffix.count)).trimmingCharacters(in: trimChars)
            }
            if target.split(separator: " ").count <= 2 && resolveSiteOrAppTarget(for: target) != nil {
                return true
            }
        }
        return false
    }

    /// Multi-word phrases that unambiguously mean "put Jarvis dormant right now" (safe to trigger on live partials).
    public nonisolated static func matchesUnambiguousSleepPhrase(in text: String) -> Bool {
        let low = text.lowercased()
        guard !looksLikeThirdPersonOrHypothetical(low) else { return false }
        return VoiceLexicon.active.sleepPhrases.contains { low.contains($0) }
    }

    /// Recognizes explicit sleep / dormant commands (including standalone "sleep" / "jarvis sleep" / "dormant")
    /// without false-triggering on hypothetical talk or commands like "set mac sleep timer".
    public nonisolated static func isDirectSleepCommand(_ raw: String, wakeWord: String = "jarvis") -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let cleaned = raw.trimmingCharacters(in: trimChars)
        guard !cleaned.isEmpty, !looksLikeThirdPersonOrHypothetical(cleaned) else { return false }

        // Strip optional leading wake word ("Jarvis, sleep", "Hey Jarvis stop listening")
        let strippedLead = stripLeadingWakeWord(in: cleaned, wakeWord: wakeWord) ?? cleaned
        var low = strippedLead.lowercased().trimmingCharacters(in: trimChars)
        guard !low.isEmpty else { return false }

        // Strip polite prefix/suffix words ("okay sleep please", "stop listening jarvis now")
        for prefix in ["okay ", "ok ", "alright ", "all right ", "hey ", "please "] {
            if low.hasPrefix(prefix) {
                low = String(low.dropFirst(prefix.count)).trimmingCharacters(in: trimChars)
            }
        }
        let wakeLower = wakeWord.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" please", " now", " for now", " \(wakeLower)", " jarvis"] {
            if low.hasSuffix(suffix) {
                low = String(low.dropLast(suffix.count)).trimmingCharacters(in: trimChars)
            }
        }
        // Also strip a trailing phonetic wake-word variant ("stop listening elinor", "sleep jovis")
        if let lastSpace = low.lastIndex(of: " ") {
            let tailWord = String(low[low.index(after: lastSpace)...])
            if matchesWakeToken(tailWord, wakeWord: wakeWord) {
                low = String(low[..<lastSpace]).trimmingCharacters(in: trimChars)
            }
        }

        if VoiceLexicon.active.sleepExact.contains(low) { return true }

        let words = low.split(whereSeparator: { $0.isWhitespace })
        if words.count <= 6 && matchesUnambiguousSleepPhrase(in: low) {
            return true
        }
        return false
    }

    // MARK: - Instant Live-Partial Scrolling Parser (Tested)

    /// Parses instant voice scroll commands and chained repeats ("scroll down", "scroll down a little bit",
    /// "scroll down more and more and more", "page up", "scroll to the top", and 10s Scroll-Flow follow-ups
    /// like "more", "again", "a bit more", "up", "way down").
    /// Returns `isPureScroll: false` if non-scroll intent follows (e.g. "scroll down and click the second video")
    /// so Jarvis pre-scrolls live while STILL executing the follow-up goal on commit.
    public nonisolated static func parseLiveScroll(
        from rawCommand: String,
        lastDirection: LiveScrollDirection?,
        inScrollFlow: Bool
    ) -> LiveScrollParseResult? {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !looksLikeThirdPersonOrHypothetical(trimmed) else { return nil }

        let punct = CharacterSet.punctuationCharacters.union(.symbols)
        // As said, with their punctuation; `words` are the same ones bare.
        let spoken: [String] = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: punct).isEmpty }
        let words = spoken.map { $0.lowercased().trimmingCharacters(in: punct) }
        guard !words.isEmpty else { return nil }

        func match(_ phrase: [String], at idx: Int) -> Int? {
            guard idx + phrase.count <= words.count else { return nil }
            for offset in 0..<phrase.count {
                if words[idx + offset] != phrase[offset] { return nil }
            }
            return idx + phrase.count
        }

        func consumeModifier(at idx: Int) -> (mag: LiveScrollMagnitude, nextIdx: Int)? {
            if let n = match(["all", "the", "way"], at: idx) { return (.extreme, n) }
            if let n = match(["quite", "a", "lot"], at: idx) { return (.large, n) }
            if let n = match(["a", "whole", "lot"], at: idx) { return (.large, n) }
            if let n = match(["quite", "a", "bit"], at: idx) { return (.large, n) }
            if let n = match(["a", "little", "bit"], at: idx) { return (.small, n) }
            if let n = match(["a", "tiny", "bit"], at: idx) { return (.small, n) }
            if let n = match(["a", "little"], at: idx) { return (.small, n) }
            if let n = match(["little", "bit"], at: idx) { return (.small, n) }
            if let n = match(["a", "bit"], at: idx) { return (.small, n) }
            if let n = match(["a", "lot"], at: idx) { return (.large, n) }
            if let n = match(["a", "bunch"], at: idx) { return (.large, n) }
            if let n = match(["a", "ton"], at: idx) { return (.large, n) }
            if let n = match(["so", "much"], at: idx) { return (.large, n) }
            if let n = match(["really", "far"], at: idx) { return (.large, n) }
            if match(["way", "more"], at: idx) != nil { return (.large, idx + 1) } // leave "more" for caller
            guard idx < words.count else { return nil }
            switch words[idx] {
            case "slightly", "little", "bit", "tiny": return (.small, idx + 1)
            case "way", "far", "fast", "much", "lot", "heaps", "tons": return (.large, idx + 1)
            default: return nil
            }
        }

        // Skip optional polite openers ("I want you to", "I need you to", "please", "can you", "would you", "hey", "just")
        var i = 0
        while i < words.count {
            if let n = match(["i", "would", "like", "you", "to"], at: i) { i = n; continue }
            if let n = match(["i", "want", "you", "to"], at: i) { i = n; continue }
            if let n = match(["i", "need", "you", "to"], at: i) { i = n; continue }
            if let n = match(["can", "you"], at: i) { i = n; continue }
            if let n = match(["could", "you"], at: i) { i = n; continue }
            if let n = match(["would", "you"], at: i) { i = n; continue }
            if let n = match(["will", "you"], at: i) { i = n; continue }
            if ["please", "hey", "okay", "ok", "alright", "just"].contains(words[i]) {
                i += 1
                continue
            }
            break
        }

        var steps: [LiveScrollStep] = []
        var currentDir: LiveScrollDirection? = inScrollFlow ? lastDirection : nil
        var hasNonScrollRemainder = false

        while i < words.count {
            // Ignore benign chaining connectors between scroll steps
            if !steps.isEmpty && ["and", "then", "please", "now", "just"].contains(words[i]) {
                i += 1
                continue
            }

            // 1. Page down / page up
            if let n = match(["page", "down"], at: i) {
                currentDir = .down
                steps.append(LiveScrollStep(direction: .down, magnitude: .large))
                i = n
                continue
            }
            if let n = match(["page", "up"], at: i) {
                currentDir = .up
                steps.append(LiveScrollStep(direction: .up, magnitude: .large))
                i = n
                continue
            }

            // 2. Explicit "scroll ..." / "keep scrolling ..."
            let keepScrollingEnd = match(["keep", "scrolling"], at: i)
            if keepScrollingEnd != nil || words[i] == "scroll" || words[i] == "scrolling" {
                let verbEnd = keepScrollingEnd ?? (i + 1)
                if let n = match(["to", "the", "top"], at: verbEnd) ?? match(["to", "top"], at: verbEnd) {
                    currentDir = .up
                    steps.append(LiveScrollStep(direction: .up, magnitude: .extreme))
                    i = n
                    continue
                }
                if let n = match(["to", "the", "bottom"], at: verbEnd) ?? match(["to", "bottom"], at: verbEnd) {
                    currentDir = .down
                    steps.append(LiveScrollStep(direction: .down, magnitude: .extreme))
                    i = n
                    continue
                }

                let preMod = consumeModifier(at: verbEnd)
                let dirPos = preMod?.nextIdx ?? verbEnd
                let parsedDir: (dir: LiveScrollDirection, nextIdx: Int)?
                if let n = match(["back", "down"], at: dirPos) ?? match(["down"], at: dirPos) {
                    parsedDir = (.down, n)
                } else if let n = match(["back", "up"], at: dirPos) ?? match(["up"], at: dirPos) {
                    parsedDir = (.up, n)
                } else {
                    parsedDir = nil
                }

                if let d = parsedDir {
                    currentDir = d.dir
                    if let mod = preMod {
                        steps.append(LiveScrollStep(direction: d.dir, magnitude: mod.mag))
                        i = d.nextIdx
                        continue
                    }
                    // Post-direction modifier handling so live partials accelerate smoothly without double-scrolling
                    if let n = match(["to", "the", "bottom"], at: d.nextIdx) ?? match(["to", "bottom"], at: d.nextIdx) {
                        steps.append(LiveScrollStep(direction: .down, magnitude: .normal))
                        steps.append(LiveScrollStep(direction: .down, magnitude: .extreme))
                        i = n
                        continue
                    }
                    if let n = match(["to", "the", "top"], at: d.nextIdx) ?? match(["to", "top"], at: d.nextIdx) {
                        steps.append(LiveScrollStep(direction: .up, magnitude: .normal))
                        steps.append(LiveScrollStep(direction: .up, magnitude: .extreme))
                        i = n
                        continue
                    }
                    if let postMod = consumeModifier(at: d.nextIdx) {
                        let followedByMore = postMod.nextIdx < words.count
                            && ["more", "again", "further"].contains(words[postMod.nextIdx])
                        if followedByMore {
                            // e.g. "scroll down a little bit more" -> step 0 (.normal) now, leave "a little bit more" for step 1!
                            steps.append(LiveScrollStep(direction: d.dir, magnitude: .normal))
                            i = d.nextIdx
                            continue
                        }
                        switch postMod.mag {
                        case .small:
                            steps.append(LiveScrollStep(direction: d.dir, magnitude: .small))
                        case .normal:
                            steps.append(LiveScrollStep(direction: d.dir, magnitude: .normal))
                        case .large:
                            steps.append(LiveScrollStep(direction: d.dir, magnitude: .normal))
                            steps.append(LiveScrollStep(direction: d.dir, magnitude: .large))
                        case .extreme:
                            steps.append(LiveScrollStep(direction: d.dir, magnitude: .normal))
                            steps.append(LiveScrollStep(direction: d.dir, magnitude: .extreme))
                        }
                        i = postMod.nextIdx
                        continue
                    }
                    steps.append(LiveScrollStep(direction: d.dir, magnitude: .normal))
                    i = d.nextIdx
                    continue
                }

                if keepScrollingEnd != nil, let dir = currentDir ?? (inScrollFlow ? .down : nil) {
                    currentDir = dir
                    steps.append(LiveScrollStep(direction: dir, magnitude: .normal))
                    i = verbEnd
                    continue
                }

                hasNonScrollRemainder = true
                break
            }

            // 3. Continuation & Scroll-Flow short cues (ONLY when already scrolling or within 10s Scroll Flow!)
            guard (inScrollFlow || !steps.isEmpty), let activeDir = currentDir else {
                hasNonScrollRemainder = true
                break
            }

            if let n = match(["to", "the", "top"], at: i) ?? match(["to", "top"], at: i) ?? match(["all", "the", "way", "up"], at: i) {
                currentDir = .up
                steps.append(LiveScrollStep(direction: .up, magnitude: .extreme))
                i = n
                continue
            }
            if let n = match(["to", "the", "bottom"], at: i) ?? match(["to", "bottom"], at: i) ?? match(["all", "the", "way", "down"], at: i) {
                currentDir = .down
                steps.append(LiveScrollStep(direction: .down, magnitude: .extreme))
                i = n
                continue
            }
            if let n = match(["keep", "going"], at: i) ?? match(["continue"], at: i) {
                steps.append(LiveScrollStep(direction: activeDir, magnitude: .normal))
                i = n
                continue
            }
            if let mod = consumeModifier(at: i) {
                if mod.nextIdx < words.count {
                    let nextWord = words[mod.nextIdx]
                    if ["more", "again", "further"].contains(nextWord) {
                        steps.append(LiveScrollStep(direction: activeDir, magnitude: mod.mag))
                        i = mod.nextIdx + 1
                        continue
                    }
                    if nextWord == "down" {
                        currentDir = .down
                        steps.append(LiveScrollStep(direction: .down, magnitude: mod.mag))
                        i = mod.nextIdx + 1
                        continue
                    }
                    if nextWord == "up" {
                        currentDir = .up
                        steps.append(LiveScrollStep(direction: .up, magnitude: mod.mag))
                        i = mod.nextIdx + 1
                        continue
                    }
                }
                if !steps.isEmpty {
                    if mod.mag == .large || mod.mag == .extreme {
                        steps.append(LiveScrollStep(direction: activeDir, magnitude: mod.mag))
                    }
                    i = mod.nextIdx
                    continue
                }
                hasNonScrollRemainder = true
                break
            }
            if ["more", "again", "further"].contains(words[i]) {
                steps.append(LiveScrollStep(direction: activeDir, magnitude: .normal))
                i += 1
                continue
            }
            if let n = match(["back", "up"], at: i) ?? match(["up"], at: i) {
                currentDir = .up
                if let postMod = consumeModifier(at: n), postMod.mag == .small,
                   !(postMod.nextIdx < words.count && ["more", "again", "further"].contains(words[postMod.nextIdx])) {
                    steps.append(LiveScrollStep(direction: .up, magnitude: .small))
                    i = postMod.nextIdx
                } else {
                    steps.append(LiveScrollStep(direction: .up, magnitude: .normal))
                    i = n
                }
                continue
            }
            if let n = match(["back", "down"], at: i) ?? match(["down"], at: i) {
                currentDir = .down
                if let postMod = consumeModifier(at: n), postMod.mag == .small,
                   !(postMod.nextIdx < words.count && ["more", "again", "further"].contains(words[postMod.nextIdx])) {
                    steps.append(LiveScrollStep(direction: .down, magnitude: .small))
                    i = postMod.nextIdx
                } else {
                    steps.append(LiveScrollStep(direction: .down, magnitude: .normal))
                    i = n
                }
                continue
            }

            hasNonScrollRemainder = true
            break
        }

        guard !steps.isEmpty else { return nil }
        // Something of its own follows a comma, a full stop or an "and".
        let standsAlone = hasNonScrollRemainder && i > 0 && i < words.count
            && ([",", ".", ";", "!", "?"].contains(String(spoken[i - 1].suffix(1))) || ["and", "then"].contains(words[i - 1]))
        return LiveScrollParseResult(steps: steps, isPureScroll: !hasNonScrollRemainder,
                                     rest: standsAlone ? spoken[i...].joined(separator: " ") : nil)
    }

    // MARK: - Live Dictation, Speculative Target, Smart Pause & Wake Word Helpers (Tested)

    /// Recognizes Skydive-style live dictation phrases:
    /// - `"type what's up guys"` -> `LiveDictationMatch(targetBox: nil, body: "what's up guys")`
    /// - `"type in the chat what's up guys"` -> `LiveDictationMatch(targetBox: "chat", body: "what's up guys")`
    public nonisolated static func parseLiveDictation(from rawCommand: String) -> LiveDictationMatch? {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6 else { return nil }
        let low = trimmed.lowercased()
        guard !looksLikeThirdPersonOrHypothetical(low) else { return nil }

        // Never hijack multi-action commands ("type hello and click send" -> let orchestrator handle both)
        let actionChainingCues = [" and click ", " and press ", " and hit ", " and open ", " then click ", " then press "]
        if actionChainingCues.contains(where: { low.contains($0) }) { return nil }

        // Strip optional polite prefix
        var work = trimmed
        for prefix in ["please ", "can you "] {
            if work.lowercased().hasPrefix(prefix) {
                work = String(work.dropFirst(prefix.count))
                break
            }
        }

        let workLow = work.lowercased()
        // Pattern 1: "type/say/write/dictate in(to) [the] <known box noun> <body...>"
        let targetedLead: String?
        if workLow.hasPrefix("type in ") { targetedLead = "type in " }
        else if workLow.hasPrefix("type into ") { targetedLead = "type into " }
        else if workLow.hasPrefix("write in ") { targetedLead = "write in " }
        else if workLow.hasPrefix("say in ") { targetedLead = "say in " }
        else if workLow.hasPrefix("dictate in ") { targetedLead = "dictate in " }
        else { targetedLead = nil }

        if let lead = targetedLead {
            var afterLead = String(work.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
            if afterLead.lowercased().hasPrefix("the ") {
                afterLead = String(afterLead.dropFirst(4))
            }
            let afterLow = afterLead.lowercased()
            // Longest box noun match first ("chat box" before "chat", "search bar" before "search")
            for noun in liveDictationBoxNouns.sorted(by: { $0.count > $1.count }) {
                if afterLow.hasPrefix(noun + " ") {
                    let body = String(afterLead.dropFirst(noun.count + 1))
                        .trimmingCharacters(in: .whitespaces)
                    if !body.isEmpty {
                        return LiveDictationMatch(targetBox: noun, body: body)
                    }
                }
            }
            return nil
        }

        // Pattern 2: plain "type <body...>" or "dictate <body...>"
        for lead in ["type ", "dictate "] {
            if workLow.hasPrefix(lead) {
                let body = String(work.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
                if !body.isEmpty {
                    return LiveDictationMatch(targetBox: nil, body: body)
                }
            }
        }
        return nil
    }

    /// Resolve a clean website name, explicit public domain, or app name into a safe `SpeculativeTarget`.
    /// Shared by BOTH mid-speech pre-launch AND Tier-0 `open <site/app>` (~25 ms, $0)!
    public nonisolated static func resolveSiteOrAppTarget(for rawName: String) -> SpeculativeTarget? {
        let edgeTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let rawTarget = rawName.lowercased().trimmingCharacters(in: edgeTrim)
        guard !rawTarget.isEmpty else { return nil }

        let urlMap: [String: (String, String)] = [
            "x": ("https://x.com", "X"),
            "twitter": ("https://x.com", "X"),
            "x.com": ("https://x.com", "X"),
            "youtube": ("https://youtube.com", "YouTube"),
            "gmail": ("https://mail.google.com", "Gmail"),
            "github": ("https://github.com", "GitHub"),
            "reddit": ("https://reddit.com", "Reddit"),
            "linkedin": ("https://linkedin.com", "LinkedIn"),
            "chatgpt": ("https://chatgpt.com", "ChatGPT"),
            "claude": ("https://claude.ai", "Claude"),
            "google": ("https://google.com", "Google"),
            "calendar": ("https://calendar.google.com", "Google Calendar"),
            "google calendar": ("https://calendar.google.com", "Google Calendar"),
            "crazygames": ("https://www.crazygames.com", "CrazyGames"),
            "crazy games": ("https://www.crazygames.com", "CrazyGames"),
            "twitch": ("https://www.twitch.tv", "Twitch"),
            "netflix": ("https://www.netflix.com", "Netflix"),
            "amazon": ("https://www.amazon.com", "Amazon"),
            "instagram": ("https://www.instagram.com", "Instagram"),
            "wikipedia": ("https://en.wikipedia.org", "Wikipedia"),
            "linear": ("https://linear.app", "Linear"),
            "vercel": ("https://vercel.com", "Vercel"),
            "stripe": ("https://dashboard.stripe.com", "Stripe"),
            "google docs": ("https://docs.google.com", "Google Docs"),
            "google drive": ("https://drive.google.com", "Google Drive"),
            "google sheets": ("https://sheets.google.com", "Google Sheets")
        ]
        if let hit = urlMap[rawTarget] {
            return .url(hit.0, label: hit.1)
        }

        // Explicit safe public domain names (e.g. "poki.com", "openai.com", "chess dot com")
        let compactDomain = rawTarget
            .replacingOccurrences(of: " dot ", with: ".")
            .replacingOccurrences(of: " ", with: "")
        let safeTLDs = [".com", ".ai", ".io", ".org", ".dev", ".app", ".gg", ".tv", ".co", ".net"]
        if safeTLDs.contains(where: { compactDomain.hasSuffix($0) }),
           compactDomain.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }),
           let parsed = URL(string: "https://\(compactDomain)"),
           WebSearchEngine.isSafePublicHTTPURL(parsed) {
            return .url("https://\(compactDomain)", label: compactDomain)
        }

        let appMap: [String: String] = [
            "whatsapp": "WhatsApp",
            "whats app": "WhatsApp",
            "brave": "Brave Browser",
            "brave browser": "Brave Browser",
            "chrome": "Google Chrome",
            "google chrome": "Google Chrome",
            "safari": "Safari",
            "arc": "Arc",
            "slack": "Slack",
            "discord": "Discord",
            "spotify": "Spotify",
            "notes": "Notes",
            "mail": "Mail",
            "messages": "Messages",
            "imessage": "Messages",
            "finder": "Finder",
            "figma": "Figma",
            "notion": "Notion",
            "telegram": "Telegram",
            "vscode": "Visual Studio Code",
            "vs code": "Visual Studio Code"
        ]
        if let appName = appMap[rawTarget] {
            return .app(appName)
        }
        return nil
    }

    private struct STTRegex: @unchecked Sendable {
        let regex: NSRegularExpression
    }

    private nonisolated static let speculativeMultiRegex: STTRegex? = (try? NSRegularExpression(
        pattern: #"^(?:please\s+|can you\s+|could you\s+|would you\s+|i want you to\s+)?(?:open up|open|go onto|go on|go to|head to|navigate to|take me to|switch to|pull up|bring up|launch|start|visit|get on)\s+(?:the\s+|my\s+)?([a-z0-9 .]{1,24}?)\s+(?:and|then|to|so)\b"#
    )).map(STTRegex.init)
    private nonisolated static let speculativeDirectRegex: STTRegex? = (try? NSRegularExpression(
        pattern: #"^(?:please\s+|can you\s+|could you\s+|would you\s+|i want you to\s+)?(?:open up|open|go onto|go on|go to|head to|navigate to|take me to|switch to|pull up|bring up|launch|start|visit|get on)\s+(?:the\s+|my\s+)?([a-z0-9.\-]+(?:\s+[a-z0-9.\-]+)?)\s+\S+"#
    )).map(STTRegex.init)

    /// Gates mid-speech speculative pre-opening so low-confidence Earlybird partial drafts (e.g. "no..." -> "Notes")
    /// don't jump focus away before the user finishes speaking. Returns `true` when Earlybird is not active (`nil`).
    public nonisolated static func isEarlybirdConfidentForSpeculativePreOpen(_ update: EarlybirdUpdate?) -> Bool {
        guard let update else { return true }
        let tail = update.words.suffix(2)
        guard tail.count >= 2 else { return false }
        return tail.allSatisfy { $0.confidence >= 0.80 }
    }

    /// Detects a safe, unambiguous leading navigation phrase while the user is still mid-sentence
    /// (e.g. "open X and check my latest post", "go to YouTube", "open poki.com and play...").
    public nonisolated static func extractSpeculativeTarget(from partialCommand: String) -> SpeculativeTarget? {
        let low = partialCommand.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard low.count >= 6, !looksLikeThirdPersonOrHypothetical(low) else { return nil }
        let nsLow = low as NSString
        let fullRange = NSRange(location: 0, length: nsLow.length)

        // 1. Multi-clause lead ("open X and ...", "go onto WhatsApp and ...", "pull up YouTube and ...")
        if let rx = Self.speculativeMultiRegex?.regex,
           let match = rx.firstMatch(in: low, range: fullRange),
           match.numberOfRanges >= 2 {
            let rawTarget = nsLow.substring(with: match.range(at: 1))
            if let resolved = resolveSiteOrAppTarget(for: rawTarget) {
                return resolved
            }
        }

        // 2. Also pre-open known site/app ONLY once followed by a continuation word (e.g. "pull up youtube search...")
        // Standalone "open youtube" stays fast via Tier-0 (~25 ms) without prematurely pulling browser focus mid-sentence!
        if let rx = Self.speculativeDirectRegex?.regex,
           let match = rx.firstMatch(in: low, range: fullRange),
           match.numberOfRanges >= 2 {
            let candidate = nsLow.substring(with: match.range(at: 1))
            if let resolved = resolveSiteOrAppTarget(for: candidate) {
                return resolved
            }
            // Try first single word if 2-word phrase wasn't a compound name ("youtube search" -> "youtube"),
            // but skip compound Google sub-products ("google flights" -> don't prematurely open google.com).
            let googleSubProducts: Set<String> = [
                "flights", "maps", "docs", "sheets", "slides", "drive", "calendar",
                "meet", "mail", "translate", "scholar", "news", "photos", "keep",
                "store", "tv", "music", "books", "pay", "cloud", "classroom", "finance"
            ]
            let parts = candidate.split(separator: " ").map(String.init)
            if let firstWord = parts.first,
               firstWord.count >= 2,
               !(firstWord == "google" && parts.count >= 2 && googleSubProducts.contains(parts[1])),
               let resolved = resolveSiteOrAppTarget(for: firstWord) {
                return resolved
            }
        }
        return nil
    }

    public nonisolated static func looksLikeThirdPersonOrHypothetical(_ text: String) -> Bool {
        let low = text.lowercased()
        let cues = [
            "if i say", "if you say", "when i say", "when you say",
            "when the user says", "if someone says", "if you tell",
            "if i tell", "when i tell", "like if i", "for example",
            "it will stop", "it stops", "it should stop", "it'll stop",
            "talking about", "telling it to", "suppose i say"
        ]
        return cues.contains { low.contains($0) }
    }

    /// True ONLY when a stop/abort word is standalone (e.g. `"stop"`, `"please stop now"`, `"jarvis abort"`)
    /// or utterance-final — NEVER matching UI target phrases like `"click the stop button"` or negations like `"don't stop"`.
    public nonisolated static func isExplicitStopIntent(_ text: String, wakeWord: String = "jarvis") -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let trimmed = text.trimmingCharacters(in: trimChars)
        guard !trimmed.isEmpty, !looksLikeThirdPersonOrHypothetical(trimmed) else { return false }

        let stripped = stripLeadingWakeWord(in: trimmed, wakeWord: wakeWord) ?? trimmed
        let words = stripped.lowercased()
            .split { !$0.isLetter && $0 != "'" }
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return false }

        let wakeLow = wakeWord.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let trailingFillers: Set<String> = ["now", "please", "immediately", "right", "it", wakeLow, "jarvis"]
        var core = words
        while let last = core.last, core.count > 1,
              (trailingFillers.contains(last) || matchesWakeToken(last, wakeWord: wakeWord)) {
            core.removeLast()
        }
        guard let finalWord = core.last, stopWords.contains(finalWord) else {
            return false
        }
        if core.count >= 2 {
            let prev = core[core.count - 2]
            let blockedPredecessors: Set<String> = [
                "don't", "dont", "not", "never", "without",
                "the", "a", "that", "this", "click", "press", "hit", "tap", "push"
            ]
            if blockedPredecessors.contains(prev) { return false }
            if core.count >= 3 && core[core.count - 3] == "do" && prev == "not" { return false }
        }
        return true
    }

    public nonisolated static func hasTrailingContinuationWord(_ partialCommand: String) -> Bool {
        let lastWord = partialCommand
            .lowercased()
            .split { !$0.isLetter }
            .last
            .map(String.init) ?? ""
        return trailingContinuationWords.contains(lastWord)
    }

    /// Fallback silence timer (when ambient room noise keeps VAD open):
    /// 2500 ms on trailing continuation/filler words ("and", "of", "uh", "um"),
    /// 1100 ms on short 1–3 word clauses, 850 ms on complete sentences.
    public nonisolated static func recommendedSilenceMs(for partialCommand: String) -> UInt64 {
        UInt64(max(0, VoiceEndpointPolicy.fallbackSilenceMs(for: partialCommand)))
    }

    /// Guard against clipped audio buffers: never let a post-VAD Parakeet/OpenAI pass silently discard
    /// the first half of a multi-word command that Apple Speech already captured completely.
    public nonisolated static func selectBestRefinedTranscript(
        apple: String,
        refined: String
    ) -> (text: String, usedRefined: Bool) {
        let trimmedRefined = refined.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedApple = apple.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRefined.isEmpty else { return (trimmedApple, false) }
        guard !trimmedApple.isEmpty else { return (trimmedRefined, true) }

        let appleWords = trimmedApple.split(whereSeparator: { $0.isWhitespace })
        let refinedWords = trimmedRefined.split(whereSeparator: { $0.isWhitespace })

        // If Apple captured a substantial command (>= 5 words) and refined dropped > 35% of the words,
        // the PCM snapshot almost certainly clipped the beginning of the utterance — keep Apple's full command!
        if appleWords.count >= 5 && Double(refinedWords.count) < Double(appleWords.count) * 0.65 {
            return (trimmedApple, false)
        }
        return (trimmedRefined, true)
    }

    private nonisolated static var trivialOpenNoiseWords: Set<String> { VoiceLexicon.active.fillerWords }

    /// Detects small-model ASR silence/noise repetition loops (e.g. `"But I'm not. I'm not. I'm not. I'm not."`)
    /// so Earlybird noise loops never burn LLM turns.
    public nonisolated static func looksLikeASRHallucinationLoop(_ raw: String) -> Bool {
        let words = raw
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map(String.init)
            .filter { !$0.isEmpty }
        guard words.count >= 4 else { return false }

        // Check for any 1..4-word n-gram repeating >= 3 times consecutively
        for gramLen in 1...4 {
            let needed = (gramLen == 1) ? 4 : 3
            guard words.count >= gramLen * needed else { continue }
            var i = 0
            while i + gramLen * needed <= words.count {
                let slice = words[i..<(i + gramLen)]
                var reps = 1
                var pos = i + gramLen
                while pos + gramLen <= words.count && words[pos..<(pos + gramLen)].elementsEqual(slice) {
                    reps += 1
                    pos += gramLen
                    if reps >= needed { return true }
                }
                i += 1
            }
        }
        return false
    }

    /// Filters tiny 1-word open-mic breath/filler noise, bare wake-word fragments, or ASR hallucination loops
    /// locally at $0 so they never burn an LLM turn or falsely steer an active job.
    ///
    /// While one of Benson's own questions is on screen (`allowShortAnswers`), one-word replies such as
    /// "yes", "no" or "okay" are answers and pass through.
    public nonisolated static func isTrivialOpenSessionNoise(
        _ raw: String,
        wakeWord: String = "benson",
        allowShortAnswers: Bool = ShortAnswerWindow.isOpenNow
    ) -> Bool {
        if looksLikeASRHallucinationLoop(raw) { return true }
        if allowShortAnswers && ShortAnswerWindow.isShortAnswer(raw) { return false }
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let cleaned = raw.lowercased().trimmingCharacters(in: trimChars)
        guard !cleaned.isEmpty else { return true }
        let words = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return true }
        if words.count == 1 {
            let w = words[0]
            if w.count <= 2 { return true }
            if trivialOpenNoiseWords.contains(w) { return true }
            if matchesWakeToken(w, wakeWord: wakeWord) { return true }
        }
        if words.allSatisfy({ trivialOpenNoiseWords.contains($0) }) {
            return true
        }
        return false
    }

    public nonisolated static func normalizeForTimerComparison(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }
            .split(separator: " ")
            .joined(separator: " ")
    }

    public nonisolated static func extractActiveCommand(
        fullText: String,
        wakeWord: String,
        capturedViaWakeWord: Bool,
        baseline: String
    ) -> String {
        if capturedViaWakeWord {
            if let afterWake = extractAfterWakeWord(in: fullText, wakeWord: wakeWord) {
                return afterWake
            }
        }
        let delta: String
        if !baseline.isEmpty, fullText.lowercased().hasPrefix(baseline.lowercased()) {
            let tail = String(fullText.dropFirst(baseline.count))
            delta = tail.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        } else {
            delta = fullText.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        }
        // Open-Session phone-call / background-chatter wake-prefix trim:
        // If room/phone speech precedes an explicit direct wake word ("yeah see you at five Jarvis, open YouTube"),
        // strip everything before the last direct wake address while keeping noun references ("open the Jarvis folder") intact!
        if !capturedViaWakeWord,
           !delta.isEmpty,
           !looksLikeThirdPersonOrHypothetical(delta),
           let afterWake = extractAfterWakeWord(in: delta, wakeWord: wakeWord, requireDirectAddress: true),
           !afterWake.isEmpty {
            return afterWake
        }
        return delta
    }

    /// Unified canonical wake-word variants shared across Apple Speech, Earlybird, and Cloud STT.
    public nonisolated static func wakeWordVariants(for wakeWord: String) -> [String] {
        let base = wakeWord.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let curated = VoiceLexicon.active.wake.variants[base] {
            return curated
        }
        guard !base.isEmpty else { return [] }
        return [base]
    }

    /// Extra phonetic near-misses stripped ONLY after a wake-word capture is already confirmed
    /// (shared by Earlybird confidence skipping & Cloud/Parakeet transcript cleanup without causing open-air false wakes).
    public nonisolated static func phoneticWakeNearMisses(for wakeWord: String) -> [String] {
        let base = wakeWord.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return VoiceLexicon.active.wake.nearMisses[base] ?? []
    }

    // MARK: - Universal Phonetic + Fuzzy Wake-Word Matcher (Works for ANY Custom Name!)

    private nonisolated static var fuzzyBlockedCommonWords: Set<String> { VoiceLexicon.active.fuzzyBlockedWords }

    nonisolated static func normalizeWakeLetters(_ raw: String) -> String {
        var s = raw.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if s.hasSuffix("'s") || s.hasSuffix("’s") {
            s = String(s.dropLast(2))
        }
        return String(s.filter { $0 >= "a" && $0 <= "z" })
    }

    /// Metaphone-inspired English phonetic skeleton (preserves vowel onset, collapses silent/double letters & digraphs)
    /// so any custom wake word matches natural STT misspellings (e.g. `"Eleanor"` <-> `"elinor"`/`"ellenor"`/`"elenore"`,
    /// `"Jarvis"` <-> `"jovis"`/`"gervis"`, `"Alfred"` <-> `"alfrid"`, `"Sophie"` <-> `"sofi"`).
    public nonisolated static func phoneticCode(_ rawWord: String) -> String {
        let word = normalizeWakeLetters(rawWord)
        let chars = Array(word)
        let n = chars.count
        guard n > 0 else { return "" }

        func isVowel(_ ch: Character) -> Bool {
            ch == "a" || ch == "e" || ch == "i" || ch == "o" || ch == "u" || ch == "y"
        }

        var out: [Character] = []
        out.reserveCapacity(n)
        func emit(_ ch: Character) {
            if out.last != ch {
                out.append(ch)
            }
        }

        var i = 0
        if isVowel(chars[0]) {
            emit("a")
            i = 1
        } else if n >= 2 {
            let a = chars[0], b = chars[1]
            if (a == "k" && b == "n") || (a == "g" && b == "n") {
                emit("n"); i = 2
            } else if a == "w" && b == "r" {
                emit("r"); i = 2
            } else if a == "p" && b == "s" {
                emit("s"); i = 2
            }
        }

        while i < n {
            let c = chars[i]
            let next: Character? = (i + 1 < n) ? chars[i + 1] : nil
            let prev: Character? = (i > 0) ? chars[i - 1] : nil
            if isVowel(c) {
                i += 1
                continue
            }
            switch c {
            case "p":
                if next == "h" { emit("f"); i += 2 } else { emit("p"); i += 1 }
            case "c":
                if next == "h" {
                    let afterH: Character? = (i + 2 < n) ? chars[i + 2] : nil
                    if afterH == "l" || afterH == "r" { emit("k") } else { emit("j") }
                    i += 2
                } else if next == "k" {
                    emit("k"); i += 2
                } else if next == "e" || next == "i" || next == "y" {
                    emit("s"); i += 1
                } else {
                    emit("k"); i += 1
                }
            case "s":
                if next == "h" { emit("x"); i += 2 } else { emit("s"); i += 1 }
            case "t":
                if next == "h" { emit("0"); i += 2 } else { emit("t"); i += 1 }
            case "g":
                if next == "h" {
                    i += 2
                } else if next == "e" || next == "i" || next == "y" {
                    emit("j"); i += 1
                } else {
                    emit("g"); i += 1
                }
            case "d":
                if next == "g", i + 2 < n, (chars[i + 2] == "e" || chars[i + 2] == "i" || chars[i + 2] == "y") {
                    emit("j"); i += 2
                } else {
                    emit("d"); i += 1
                }
            case "w":
                if next == "h" {
                    emit("w"); i += 2
                } else if let nx = next, isVowel(nx) {
                    emit("w"); i += 1
                } else {
                    i += 1
                }
            case "h":
                if i == 0 || (prev.map { !isVowel($0) } == true && next.map(isVowel) == true) {
                    emit("h")
                }
                i += 1
            case "z":
                emit("s"); i += 1
            case "q":
                emit("k"); i += 1
            case "x":
                emit("k"); emit("s"); i += 1
            default:
                emit(c); i += 1
            }
        }
        return String(out)
    }

    private nonisolated static func initialSoundClass(_ letters: String) -> Character? {
        let code = phoneticCode(letters)
        guard let first = code.first else { return nil }
        switch first {
        case "b", "p": return "b"
        case "f", "v": return "f"
        case "j", "x": return "j"
        default: return first
        }
    }

    /// Optimal String Alignment (Damerau-Levenshtein) edit distance supporting single-character insertions,
    /// deletions, substitutions, and adjacent transpositions.
    public nonisolated static func damerauLevenshtein(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        let m = a.count
        let n = b.count
        if m == 0 { return n }
        if n == 0 { return m }

        var d = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { d[i][0] = i }
        for j in 0...n { d[0][j] = j }

        for i in 1...m {
            for j in 1...n {
                let cost = (a[i - 1] == b[j - 1]) ? 0 : 1
                var best = min(
                    d[i - 1][j] + 1,
                    min(d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                )
                if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                    best = min(best, d[i - 2][j - 2] + 1)
                }
                d[i][j] = best
            }
        }
        return d[m][n]
    }

    /// Universal single-token wake-word matcher: exact match + curated variants + phonetic skeleton + bounded edit distance.
    /// Safe against common English false positives (`"jar"`, `"service"`, `"nervous"`, `"another"`, `"earlier"`, `"error"`).
    public nonisolated static func matchesWakeToken(
        _ rawCandidate: String,
        wakeWord: String,
        includeNearMisses: Bool = false,
        requireExactPhonetic: Bool = false
    ) -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let candLow = rawCandidate.lowercased().trimmingCharacters(in: trimChars)
        let wakeLow = wakeWord.lowercased().trimmingCharacters(in: trimChars)
        guard !candLow.isEmpty, !wakeLow.isEmpty else { return false }

        if candLow == wakeLow { return true }

        // Curated exact aliases (e.g. "jarvis" variants)
        if wakeWordVariants(for: wakeLow).contains(candLow) {
            return true
        }
        if phoneticWakeNearMisses(for: wakeLow).contains(candLow) {
            return includeNearMisses
        }

        let cand = normalizeWakeLetters(candLow)
        let target = normalizeWakeLetters(wakeLow)
        guard !cand.isEmpty, !target.isEmpty else { return false }
        if cand == target { return true }

        // Require >= 4 letters for fuzzy matching so short wake words ("Hal", "Max") never false-wake on everyday words
        guard target.count >= 4, cand.count >= 3 else { return false }
        if fuzzyBlockedCommonWords.contains(cand) { return false }

        let maxLenDiff = max(2, target.count / 3)
        guard abs(cand.count - target.count) <= maxLenDiff else { return false }

        // Initial sound class must align ("service"/"nervous" never match "jarvis"; "cleaner" never matches "eleanor")
        guard initialSoundClass(cand) == initialSoundClass(target) else { return false }

        let pCand = phoneticCode(cand)
        let pTarget = phoneticCode(target)
        let rawDist = damerauLevenshtein(cand, target)

        // Case 1: Identical phonetic skeleton (e.g. "eleanor" <-> "elinor"/"ellenor"/"elenore", "alfred" <-> "alfrid")
        if pCand == pTarget {
            let maxRaw = (target.count >= 5) ? 3 : 1
            return rawDist <= maxRaw
        }
        if requireExactPhonetic {
            return false
        }

        // Case 2: 1-edit phonetic skeleton on longer names >= 5 letters (e.g. "jarvis" <-> "jovis"/"javis", "athena" <-> "atena")
        if target.count >= 5, pTarget.count >= 3, pCand.count >= 2 {
            let pDist = damerauLevenshtein(pCand, pTarget)
            if pDist == 1 && rawDist <= 2 {
                return true
            }
        }
        return false
    }

    nonisolated static func tokenizeWithRanges(_ text: String) -> [(text: String, range: Range<String.Index>)] {
        var tokens: [(String, Range<String.Index>)] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex && !(text[idx].isLetter || text[idx].isNumber) {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let start = idx
            while idx < text.endIndex {
                let ch = text[idx]
                if ch.isLetter || ch.isNumber {
                    idx = text.index(after: idx)
                } else if (ch == "'" || ch == "’"),
                          text.index(after: idx) < text.endIndex,
                          text[text.index(after: idx)].isLetter {
                    idx = text.index(after: idx)
                } else {
                    break
                }
            }
            tokens.append((String(text[start..<idx]), start..<idx))
        }
        return tokens
    }

    private nonisolated static var wakeVocativeGreetings: Set<String> { VoiceLexicon.active.vocativeGreetings }
    private nonisolated static var wakeCoreActionVerbs: Set<String> { VoiceLexicon.active.coreActionVerbs }
    private nonisolated static var wakePoliteModalStarters: Set<String> { VoiceLexicon.active.politeModalStarters }

    nonisolated static func findWakeMatchRanges(
        in transcript: String,
        wakeWord: String,
        includeNearMisses: Bool = false
    ) -> [Range<String.Index>] {
        let wakeTokens = wakeWord
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !wakeTokens.isEmpty else { return [] }

        let tokens = tokenizeWithRanges(transcript)
        guard !tokens.isEmpty else { return [] }

        func isInlineGap(_ start: String.Index, _ end: String.Index) -> Bool {
            guard start <= end else { return false }
            return !transcript[start..<end].contains(where: { $0 == "." || $0 == "!" || $0 == "?" || $0 == "\n" || $0 == ";" })
        }

        func hasGatedNearMissContext(startIdx: Int, endIdx: Int) -> Bool {
            if startIdx > 0, isInlineGap(tokens[startIdx - 1].range.upperBound, tokens[startIdx].range.lowerBound) {
                let prevNorm = normalizeWakeLetters(tokens[startIdx - 1].text)
                if wakeVocativeGreetings.contains(prevNorm) {
                    return true
                }
            }
            if endIdx + 1 < tokens.count, isInlineGap(tokens[endIdx].range.upperBound, tokens[endIdx + 1].range.lowerBound) {
                let nextNorm = normalizeWakeLetters(tokens[endIdx + 1].text)
                if wakeCoreActionVerbs.contains(nextNorm) {
                    return true
                }
                if wakePoliteModalStarters.contains(nextNorm),
                   endIdx + 2 < tokens.count,
                   isInlineGap(tokens[endIdx + 1].range.upperBound, tokens[endIdx + 2].range.lowerBound),
                   normalizeWakeLetters(tokens[endIdx + 2].text) == "you" {
                    return true
                }
            }
            return false
        }

        var byStart: [String.Index: Range<String.Index>] = [:]
        func record(_ range: Range<String.Index>) {
            if let existing = byStart[range.lowerBound] {
                if range.upperBound > existing.upperBound {
                    byStart[range.lowerBound] = range
                }
            } else {
                byStart[range.lowerBound] = range
            }
        }

        if wakeTokens.count == 1 {
            let target = wakeTokens[0]
            let targetLetters = normalizeWakeLetters(target)
            for i in 0..<tokens.count {
                let allowNearMiss = includeNearMisses || hasGatedNearMissContext(startIdx: i, endIdx: i)
                if matchesWakeToken(tokens[i].text, wakeWord: target, includeNearMisses: allowNearMiss) {
                    record(tokens[i].range)
                }
                // Split-word STT support for >= 6-letter wake words ("ella nor" -> "Eleanor", "jar vis" -> "Jarvis")
                if i + 1 < tokens.count, targetLetters.count >= 6 {
                    let leftLetters = normalizeWakeLetters(tokens[i].text)
                    let rightLetters = normalizeWakeLetters(tokens[i + 1].text)
                    let gap = transcript[tokens[i].range.upperBound..<tokens[i + 1].range.lowerBound]
                    let gapClean = gap.allSatisfy { $0.isWhitespace || $0 == "-" }
                    if gapClean, leftLetters.count >= 2, rightLetters.count >= 2 {
                        let joined = leftLetters + rightLetters
                        if damerauLevenshtein(joined, targetLetters) <= 2,
                           matchesWakeToken(joined, wakeWord: target, includeNearMisses: false, requireExactPhonetic: true) {
                            record(tokens[i].range.lowerBound..<tokens[i + 1].range.upperBound)
                        }
                    }
                }
            }
        } else {
            // Multi-word custom wake word (e.g. "Hey Eleanor") — match every word phonetically in sequence!
            let k = wakeTokens.count
            if tokens.count >= k {
                for i in 0...(tokens.count - k) {
                    let allowTailNearMiss = includeNearMisses || hasGatedNearMissContext(startIdx: i + k - 1, endIdx: i + k - 1)
                    var allMatch = true
                    for j in 0..<k {
                        let allowTokNearMiss = (j == k - 1) ? allowTailNearMiss : includeNearMisses
                        if !matchesWakeToken(tokens[i + j].text, wakeWord: wakeTokens[j], includeNearMisses: allowTokNearMiss) {
                            allMatch = false
                            break
                        }
                    }
                    if allMatch {
                        record(tokens[i].range.lowerBound..<tokens[i + k - 1].range.upperBound)
                    }
                }
            }
        }

        return byStart.values.sorted { $0.lowerBound < $1.lowerBound }
    }

    /// Strip a wake word ONLY if it appears at the very beginning of `transcript` (e.g. `"Hey Jarvis, open X"`, `"Elinor open Safari"`).
    public nonisolated static func stripLeadingWakeWord(in transcript: String, wakeWord: String) -> String? {
        let trimmed = transcript.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !trimmed.isEmpty else { return nil }
        // A wake phrase that itself starts with a greeting ("hey benson") must be matched whole first.
        if let first = findWakeMatchRanges(in: trimmed, wakeWord: wakeWord).first, first.lowerBound == trimmed.startIndex {
            return String(trimmed[first.upperBound...])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        }
        var work = trimmed
        for greeting in ["hey ", "hi ", "ok ", "okay ", "yo "] {
            if work.lowercased().hasPrefix(greeting) {
                work = String(work.dropFirst(greeting.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        let matches = findWakeMatchRanges(in: work, wakeWord: wakeWord)
        if let first = matches.first, first.lowerBound == work.startIndex {
            return String(work[first.upperBound...])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        }
        return nil
    }

    /// The wake phrase that addresses Benson in a transcript of a wake-word capture, as the text cleanup sees it
    /// (`TranscriptHelpers.cleanRefinedTranscript`): a leading one (after an optional greeting, near misses such as
    /// "Bensen" or "Benes" included because the wake word was already heard), else the last direct address that
    /// still has words after it. Nil when Benson is not addressed, or nothing follows.
    public nonisolated static func addressingWakeRange(
        in transcript: String,
        wakeWord: String,
        leadingOnly: Bool = false
    ) -> Range<String.Index>? {
        let edge = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        func hasWordsAfter(_ range: Range<String.Index>) -> Bool {
            !transcript[range.upperBound...].trimmingCharacters(in: edge).isEmpty
        }
        let tokens = tokenizeWithRanges(transcript)
        guard let first = tokens.first else { return nil }
        // Near misses ("Bensen", "Benes") only when the wake word was already heard (a wake-word capture).
        let matches = findWakeMatchRanges(in: transcript, wakeWord: wakeWord, includeNearMisses: !leadingOnly)
        if let lead = matches.first(where: { $0.lowerBound == first.range.lowerBound }), hasWordsAfter(lead) {
            return lead
        }
        let greetings: Set<String> = ["hey", "hi", "ok", "okay", "yo", "um", "uh", "oh", "so"]
        if tokens.count >= 2, greetings.contains(first.text.lowercased()),
           let lead = matches.first(where: { $0.lowerBound == tokens[1].range.lowerBound }), hasWordsAfter(lead) {
            return lead
        }
        if leadingOnly { return nil }
        return directAddressWakeRange(in: transcript, wakeWord: wakeWord, requireNonEmptyRemainder: true)
    }

    /// The match `extractAfterWakeWord(requireDirectAddress: true)` cuts after.
    nonisolated static func directAddressWakeRange(
        in transcript: String,
        wakeWord: String,
        requireNonEmptyRemainder: Bool = false
    ) -> Range<String.Index>? {
        let ordered = findWakeMatchRanges(in: transcript, wakeWord: wakeWord)
        guard !ordered.isEmpty else { return nil }
        let nonAddressPrecedingWords = VoiceLexicon.active.nonAddressPrecedingWords
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        func isPrecededDirectlyByNonAddress(_ range: Range<String.Index>) -> Bool {
            guard range.lowerBound > transcript.startIndex else { return false }
            let prefix = transcript[..<range.lowerBound]
            guard let lastChar = prefix.last, lastChar.isWhitespace else { return false }
            let trimmedRight = prefix.reversed().drop(while: { $0.isWhitespace })
            let wordChars = trimmedRight.prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" })
            guard !wordChars.isEmpty else { return false }
            let prevWord = String(wordChars.reversed()).lowercased().replacingOccurrences(of: "’", with: "'")
            return nonAddressPrecedingWords.contains(prevWord)
        }
        let direct = ordered.filter { !isPrecededDirectlyByNonAddress($0) }
        if let lastNonEmpty = direct.last(where: { !transcript[$0.upperBound...].trimmingCharacters(in: trimChars).isEmpty }) {
            return lastNonEmpty
        }
        return requireNonEmptyRemainder ? nil : direct.last
    }

    /// Picks the **last** wake-word address in `transcript` so stale earlier wake words in a rolling buffer
    /// never trap newer commands, while still preserving noun-modifier references like `"Jarvis, open the Jarvis folder"`.
    /// Supports exact, curated, and universal phonetic fuzzy matching for ANY custom wake word!
    public nonisolated static func extractAfterWakeWord(
        in transcript: String,
        wakeWord: String,
        requireDirectAddress: Bool = false
    ) -> String? {
        let ordered = findWakeMatchRanges(in: transcript, wakeWord: wakeWord)
        guard !ordered.isEmpty else { return nil }

        // Skip matches preceded directly (no punctuation) by a determiner, copula, preposition, or quote verb
        // so noun/self references like "open the Jarvis folder" or "saying Hi, this is Benson" never wipe the command.
        let nonAddressPrecedingWords = VoiceLexicon.active.nonAddressPrecedingWords
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        func isPrecededDirectlyByNonAddress(_ range: Range<String.Index>) -> Bool {
            guard range.lowerBound > transcript.startIndex else { return false }
            let prefix = transcript[..<range.lowerBound]
            guard let lastChar = prefix.last, lastChar.isWhitespace else { return false }
            let trimmedRight = prefix.reversed().drop(while: { $0.isWhitespace })
            let wordChars = trimmedRight.prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" })
            guard !wordChars.isEmpty else { return false }
            let prevWord = String(wordChars.reversed()).lowercased().replacingOccurrences(of: "’", with: "'")
            return nonAddressPrecedingWords.contains(prevWord)
        }
        func trimmedRemainder(after range: Range<String.Index>) -> String {
            String(transcript[range.upperBound...]).trimmingCharacters(in: trimChars)
        }

        let directMatches = ordered.filter { !isPrecededDirectlyByNonAddress($0) }
        let chosen: Range<String.Index>
        if let lastNonEmpty = directMatches.last(where: { !trimmedRemainder(after: $0).isEmpty }) {
            chosen = lastNonEmpty
        } else if let lastDirect = directMatches.last {
            chosen = lastDirect
        } else if requireDirectAddress {
            return nil
        } else {
            chosen = ordered.last!
        }

        return trimmedRemainder(after: chosen)
    }

    /// A spoken answer to the confirmation card: true to allow, false to deny, nil when it is neither. A "not"
    /// anywhere makes it a no ("don't allow that"): asking again is better than doing something unwanted.
    nonisolated static func confirmationAnswer(in text: String, lexicon: VoiceLexicon.Resolved) -> Bool? {
        let low = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let isNegated = low.split { !$0.isLetter && $0 != "'" }.contains { word in
            // Speech recognition may leave out the apostrophe ("cant").
            word.hasSuffix("n't") || ["not", "never", "cannot"].contains(word)
                || (word.hasSuffix("nt") && verbsJoinedToNot.contains(String(word.dropLast(2))))
        }
        if isNegated || matchesAnyPhrase(in: low, phrases: lexicon.denyWords) { return false }
        return matchesAnyPhrase(in: low, phrases: lexicon.confirmWords) ? true : nil
    }

    private nonisolated static let verbsJoinedToNot: Set<String> = [
        "do", "does", "did", "ca", "could", "wo", "would", "should", "must", "is", "are", "was", "were", "has", "have", "had"
    ]

    nonisolated static func matchesAnyPhrase(in text: String, phrases: Set<String>) -> Bool {
        let words = Set(text.split { !$0.isLetter }.map(String.init))
        for phrase in phrases {
            // Multi-word phrases, and words with a hyphen or apostrophe ("vas-y"), match as substrings.
            if phrase.contains(where: { !$0.isLetter }) {
                if text.contains(phrase) { return true }
            } else if words.contains(phrase) {
                return true
            }
        }
        return false
    }
}
