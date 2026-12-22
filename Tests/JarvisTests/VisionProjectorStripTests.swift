import Foundation
import XCTest
@testable import JarvisCore

/// The vision-only projector made on the Mac: only the audio parts go, everything else is copied byte for
/// byte, and the original is deleted only after the copy matches its pinned hash.
final class VisionProjectorStripTests: XCTestCase {

    private typealias S = VisionProjectorStrip

    private struct Tensor {
        let name: String
        let dims: [UInt64]
        let bytes: Data
    }

    /// A small GGUF v3 mmproj with a vision and an audio part.
    private func makeGGUF() -> (data: Data, tensors: [Tensor]) {
        func kv(_ key: String, _ type: UInt32, _ raw: Data) -> Data { S.ggufString(key) + S.le32(type) + raw }
        let floats = Data([0, 0, 0, 63, 0, 0, 0, 63, 0, 0, 0, 63])
        let kvs: [Data] = [
            kv("general.architecture", 8, S.ggufString("clip")),
            kv("general.alignment", 4, S.le32(32)),
            kv("clip.has_vision_encoder", 7, Data([1])),
            kv("clip.vision.image_mean", 9, S.le32(6) + S.le64(3) + floats),
            kv("clip.has_audio_encoder", 7, Data([1])),
            kv("clip.audio.block_count", 4, S.le32(4)),
            kv("clip.has_gen_audio_encoder", 7, Data([1])),
            kv("clip.gen.audio.projector_type", 8, S.ggufString("lfm")),
            kv("clip.vision.projector_type", 8, S.ggufString("lfm2"))
        ]
        let tensors = [
            Tensor(name: "v.blk.0.attn.weight", dims: [4, 2], bytes: Data((0..<32).map { UInt8($0) })),
            Tensor(name: "a.blk.0.conv.weight", dims: [8], bytes: Data((0..<32).map { UInt8(100 + $0) })),
            Tensor(name: "mm.0.weight", dims: [4], bytes: Data((0..<16).map { UInt8(200 + $0) })),
            Tensor(name: "mm.a.mlp.0.weight", dims: [4], bytes: Data(repeating: 7, count: 16)),
            Tensor(name: "v.patch_embd.weight", dims: [3], bytes: Data([9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2]))
        ]
        var offsets: [UInt64] = []
        var cursor: UInt64 = 0
        for t in tensors {
            cursor += (32 - cursor % 32) % 32
            offsets.append(cursor)
            cursor += UInt64(t.bytes.count)
        }
        var head = Data("GGUF".utf8) + S.le32(3) + S.le64(UInt64(tensors.count)) + S.le64(UInt64(kvs.count))
        for k in kvs { head.append(k) }
        for (t, off) in zip(tensors, offsets) {
            head.append(S.ggufString(t.name))
            head.append(S.le32(UInt32(t.dims.count)))
            for d in t.dims { head.append(S.le64(d)) }
            head.append(S.le32(0))
            head.append(S.le64(off))
        }
        head.append(Data(count: (32 - head.count % 32) % 32))
        var body = Data()
        for (t, off) in zip(tensors, offsets) {
            body.append(Data(count: Int(off) - body.count))
            body.append(t.bytes)
        }
        return (head + body, tensors)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("benson-mmproj-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testStripKeepsVisionByteForByteAndMarksAudioAbsent() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (data, tensors) = makeGGUF()
        let src = dir.appendingPathComponent("in.gguf")
        let dst = dir.appendingPathComponent("out.gguf")
        try data.write(to: src)
        try S.write(from: src, to: dst)

        let out = try Data(contentsOf: dst)
        let header = try S.parseHeader(out)
        XCTAssertEqual(header.tensors.map(\.name), ["v.blk.0.attn.weight", "mm.0.weight", "v.patch_embd.weight"])
        XCTAssertEqual(header.tensors.map(\.dims), [[4, 2], [4], [3]])
        let keys = header.keyValues.map(\.key)
        XCTAssertFalse(keys.contains { $0.hasPrefix("clip.audio.") || $0.hasPrefix("clip.gen.audio.") })
        XCTAssertTrue(keys.contains("clip.vision.image_mean"))
        XCTAssertTrue(keys.contains("clip.vision.projector_type"))
        for flag in ["clip.has_audio_encoder", "clip.has_gen_audio_encoder"] {
            XCTAssertEqual(header.keyValues.first { $0.key == flag }?.raw, Data([0]), flag)
        }
        XCTAssertEqual(header.keyValues.first { $0.key == "clip.has_vision_encoder" }?.raw, Data([1]))
        // Each kept tensor's bytes, at its new aligned offset.
        for t in header.tensors {
            XCTAssertEqual(t.offset % 32, 0)
            let original = tensors.first { $0.name == t.name }!.bytes
            let start = Int(header.dataStart + t.offset)
            XCTAssertEqual(out.subdata(in: start..<(start + original.count)), original, t.name)
        }
        // Deterministic: the same input gives the same file.
        let again = dir.appendingPathComponent("again.gguf")
        try S.write(from: src, to: again)
        XCTAssertEqual(try Data(contentsOf: again), out)
    }

    func testRefusesFilesWithoutAudioOrDamaged() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (data, _) = makeGGUF()
        let src = dir.appendingPathComponent("in.gguf")
        let stripped = dir.appendingPathComponent("stripped.gguf")
        try data.write(to: src)
        try S.write(from: src, to: stripped)
        XCTAssertThrowsError(try S.write(from: stripped, to: dir.appendingPathComponent("twice.gguf")), "nothing left to remove")
        let cut = dir.appendingPathComponent("cut.gguf")
        try data.prefix(200).write(to: cut)
        XCTAssertThrowsError(try S.write(from: cut, to: dir.appendingPathComponent("x.gguf")))
        let notGGUF = dir.appendingPathComponent("not.gguf")
        try Data("hello".utf8).write(to: notGGUF)
        XCTAssertThrowsError(try S.write(from: notGGUF, to: dir.appendingPathComponent("y.gguf")))
    }

    /// The install step: original checked, copy checked against its own hash, then the original removed.
    func testMakeVisionProjectorVerifiesThenDeletesTheOriginal() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (data, _) = makeGGUF()
        let originalURL = dir.appendingPathComponent("orig.gguf")
        try data.write(to: originalURL)
        let original = LocalClickModelInfo.File(name: "orig.gguf", sha256: try LocalClickModelFiles.sha256Hex(of: originalURL), size: Int64(data.count))
        let reference = dir.appendingPathComponent("reference.gguf")
        try S.write(from: originalURL, to: reference)
        let refSize = Int64((try FileManager.default.attributesOfItem(atPath: reference.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let vision = LocalClickModelInfo.File(name: "orig.vision.gguf", sha256: try LocalClickModelFiles.sha256Hex(of: reference), size: refSize)
        try FileManager.default.removeItem(at: reference)

        // A copy interrupted by an earlier launch is cleared first.
        try Data("half".utf8).write(to: dir.appendingPathComponent("orig.vision.gguf.partial"))
        try LocalClickModelFiles.makeVisionProjector(in: dir, original: original, vision: vision)
        XCTAssertTrue(LocalClickModelFiles.isVerified(vision, in: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path), "the original goes once the copy is checked")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("orig.vision.gguf.partial").path))
        // Running it again is harmless.
        XCTAssertNoThrow(try LocalClickModelFiles.makeVisionProjector(in: dir, original: original, vision: vision))
    }

    func testAWrongCopyKeepsTheOriginal() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (data, _) = makeGGUF()
        let originalURL = dir.appendingPathComponent("orig.gguf")
        try data.write(to: originalURL)
        let original = LocalClickModelInfo.File(name: "orig.gguf", sha256: try LocalClickModelFiles.sha256Hex(of: originalURL), size: Int64(data.count))
        let vision = LocalClickModelInfo.File(name: "orig.vision.gguf", sha256: String(repeating: "0", count: 64), size: 1)
        XCTAssertThrowsError(try LocalClickModelFiles.makeVisionProjector(in: dir, original: original, vision: vision))
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("orig.vision.gguf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("orig.vision.gguf.partial").path))
    }

    func testADamagedOriginalIsRemovedForADownloadAgain() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (data, _) = makeGGUF()
        let originalURL = dir.appendingPathComponent("orig.gguf")
        try data.write(to: originalURL)
        let original = LocalClickModelInfo.File(name: "orig.gguf", sha256: String(repeating: "a", count: 64), size: Int64(data.count))
        let vision = LocalClickModelInfo.File(name: "orig.vision.gguf", sha256: String(repeating: "0", count: 64), size: 1)
        XCTAssertThrowsError(try LocalClickModelFiles.makeVisionProjector(in: dir, original: original, vision: vision))
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))
    }

    /// With `BENSON_MMPROJ_IN` naming Kareem's original projector, strips it and checks the result against
    /// the pinned hash (how the pinned values were made).
    func testRealProjectorMatchesItsPinnedHash() throws {
        guard let path = ProcessInfo.processInfo.environment["BENSON_MMPROJ_IN"] else {
            throw XCTSkip("Set BENSON_MMPROJ_IN to the original mmproj to check the pinned hash.")
        }
        let src = URL(fileURLWithPath: path)
        XCTAssertEqual(try LocalClickModelFiles.sha256Hex(of: src), LocalClickModelInfo.projector.sha256)
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BENSON_MMPROJ_OUT"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("vision-\(UUID().uuidString).gguf").path)
        try S.write(from: src, to: out)
        let sha = try LocalClickModelFiles.sha256Hex(of: out)
        let size = (try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber)?.int64Value ?? 0
        print("VISIONPROJECTOR sha256 \(sha) size \(size)")
        XCTAssertEqual(sha, LocalClickModelInfo.visionProjector.sha256)
        XCTAssertEqual(size, LocalClickModelInfo.visionProjector.size)
        if ProcessInfo.processInfo.environment["BENSON_MMPROJ_OUT"] == nil { try? FileManager.default.removeItem(at: out) }

        // The install step on the real file, in a scratch folder.
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.copyItem(at: src, to: LocalClickModelFiles.url(for: LocalClickModelInfo.projector, in: dir))
        try LocalClickModelFiles.makeVisionProjector(in: dir)
        XCTAssertTrue(LocalClickModelFiles.isVerified(LocalClickModelInfo.visionProjector, in: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: LocalClickModelFiles.url(for: LocalClickModelInfo.projector, in: dir).path))
    }

    func testOnlyTheVisionProjectorIsLoaded() {
        XCTAssertNotEqual(LocalClickModelInfo.visionProjector.name, LocalClickModelInfo.projector.name)
        XCTAssertEqual(LocalClickModelInfo.files.map(\.name), [LocalClickModelInfo.weights.name, LocalClickModelInfo.projector.name],
                       "the download stays Kareem's original files")
        XCTAssertEqual(LocalClickModelInfo.visionProjector.sha256.count, 64)
        XCTAssertGreaterThan(LocalClickModelInfo.visionProjector.size, 100_000_000)
        XCTAssertLessThan(LocalClickModelInfo.visionProjector.size, LocalClickModelInfo.projector.size)
    }
}
