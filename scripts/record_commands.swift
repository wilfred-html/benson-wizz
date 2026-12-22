#!/usr/bin/env swift
// Records the owner reading typical Benson commands, for the speech recognition evaluation
// (the speech tests). Run from Terminal (macOS asks for microphone access the first time):
//
//     swift scripts/record_commands.swift            record every command not yet recorded
//     swift scripts/record_commands.swift --redo     record them all again
//
// Each command is shown one at a time. Press Enter, say it the way you would to Benson, press
// Enter again. Recordings stay on this Mac in TestData/owner-voice/ (git-ignored): mono WAV at
// the microphone's own rate, plus manifest.json with what was read. Nothing is uploaded.
// Then rerun the evaluation (scripts/stt_eval/run_eval.sh) and it picks them up.

import AVFoundation
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let repo = scriptDir.deletingLastPathComponent()
let outDir = repo.appendingPathComponent("TestData/owner-voice", isDirectory: true)
let commandsURL = scriptDir.appendingPathComponent("stt_eval/commands.json")
let redo = CommandLine.arguments.contains("--redo")

// About a third of the prompts start with the wake word, the way Benson is used hands-free.
let wakeIDs: Set<String> = ["o02", "o05", "o09", "o13", "o16", "o18", "o21", "o24", "o27", "o31"]

struct Prompt {
    let id: String
    let text: String
    let names: [String]
    let wake: Bool
}

func loadPrompts() -> [Prompt] {
    guard let data = try? Data(contentsOf: commandsURL),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let en = root["en"] as? [[String: Any]] else {
        print("Could not read \(commandsURL.path)")
        exit(1)
    }
    return en.compactMap { item in
        guard let id = item["id"] as? String, let text = item["text"] as? String else { return nil }
        let names = item["names"] as? [String] ?? []
        if wakeIDs.contains(id) {
            let lowered = text.prefix(1).lowercased() + text.dropFirst()
            return Prompt(id: id, text: "Benson, " + lowered, names: ["Benson"] + names, wake: true)
        }
        return Prompt(id: id, text: text, names: names, wake: text.hasPrefix("Benson"))
    }
}

/// Collects microphone samples (first channel) at the device rate; keeps the last second while idle
/// so a word started just before Enter is not lost.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recording = false
    private var samples: [Float] = []
    private var recent: [Float] = []
    let rate: Double

    init(rate: Double) { self.rate = rate }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let ch = buffer.floatChannelData?[0] else { return }
        let chunk = Array(UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
        lock.lock()
        defer { lock.unlock() }
        if recording {
            samples += chunk
        } else {
            recent += chunk
            let keep = Int(rate)
            if recent.count > keep { recent.removeFirst(recent.count - keep) }
        }
    }

    func start() {
        lock.lock()
        // Half a second from before Enter.
        samples = Array(recent.suffix(Int(rate * 0.5)))
        recording = true
        lock.unlock()
    }

    func stop() -> [Float] {
        lock.lock()
        recording = false
        let out = samples
        samples = []
        recent = []
        lock.unlock()
        return out
    }
}

func writeWAV(_ samples: [Float], rate: Int, to url: URL) throws {
    var data = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    let pcm = samples.map { Int16(max(-32_768, min(32_767, ($0 * 32_767).rounded()))) }
    data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count * 2))
    data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
    data.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count * 2))
    pcm.withUnsafeBytes { data.append(contentsOf: $0) }
    try data.write(to: url)
}

func waitForEnter() -> String {
    (readLine(strippingNewline: true) ?? "q").trimmingCharacters(in: .whitespaces).lowercased()
}

// Microphone permission.
let semaphore = DispatchSemaphore(value: 0)
var granted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
if !granted {
    AVCaptureDevice.requestAccess(for: .audio) { ok in
        granted = ok
        semaphore.signal()
    }
    semaphore.wait()
}
guard granted else {
    print("Microphone access is off for this app. Allow it in System Settings > Privacy & Security > Microphone, then run again.")
    exit(1)
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let manifestURL = outDir.appendingPathComponent("manifest.json")
var existing: [String: [String: Any]] = [:]
if let data = try? Data(contentsOf: manifestURL),
   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let recs = root["recordings"] as? [[String: Any]] {
    for r in recs { if let id = r["id"] as? String { existing[id] = r } }
}

let engine = AVAudioEngine()
let input = engine.inputNode
let format = input.outputFormat(forBus: 0)
guard format.sampleRate > 0 else {
    print("No microphone input found.")
    exit(1)
}
let recorder = Recorder(rate: format.sampleRate)
input.installTap(onBus: 0, bufferSize: 4_096, format: format) { buffer, _ in recorder.append(buffer) }
try engine.start()

let region = Locale.current.identifier(.bcp47)
let deviceName = AVCaptureDevice.default(for: .audio)?.localizedName ?? "default input"
print("Recording from \(deviceName) at \(Int(format.sampleRate)) Hz. Region \(region).")
print("For each command: press Enter, say it, press Enter. Type s to skip, r to redo the last one, q to quit.\n")

let prompts = loadPrompts()
var index = 0
var lastRecorded: Int?
func saveManifest() {
    let ordered = prompts.compactMap { existing[$0.id] }
    let root: [String: Any] = ["region": region, "device": deviceName, "recordings": ordered]
    if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: manifestURL)
    }
}

while index < prompts.count {
    let p = prompts[index]
    if !redo, existing[p.id] != nil, FileManager.default.fileExists(atPath: outDir.appendingPathComponent("\(p.id).wav").path) {
        index += 1
        continue
    }
    print("[\(index + 1)/\(prompts.count)]  \(p.text)")
    print("    Enter to start", terminator: ": ")
    let cmd = waitForEnter()
    if cmd == "q" { break }
    if cmd == "s" { index += 1; continue }
    if cmd == "r", let last = lastRecorded { index = last; continue }
    recorder.start()
    print("    recording... Enter to stop", terminator: ": ")
    _ = waitForEnter()
    Thread.sleep(forTimeInterval: 0.25)  // the end of the last word
    let samples = recorder.stop()
    let seconds = Double(samples.count) / format.sampleRate
    var peak: Float = 0
    for s in samples { peak = max(peak, abs(s)) }
    if seconds < 0.6 || peak < 0.003 {
        print("    That was empty (peak \(String(format: "%.3f", peak))). Again.\n")
        continue
    }
    let file = "\(p.id).wav"
    try writeWAV(samples, rate: Int(format.sampleRate), to: outDir.appendingPathComponent(file))
    existing[p.id] = [
        "id": p.id, "file": file, "text": p.text, "names": p.names, "wake": p.wake,
        "rate": Int(format.sampleRate), "seconds": (seconds * 100).rounded() / 100,
    ]
    saveManifest()
    print(String(format: "    saved %.1f s (peak %.2f)\n", seconds, peak))
    lastRecorded = index
    index += 1
}
engine.stop()
saveManifest()
print("\nDone: \(existing.count) recordings in \(outDir.path)")
print("Next: scripts/stt_eval/run_eval.sh  (picks these up; nothing leaves this Mac)")
