import Foundation
import XCTest
@testable import JarvisCore

/// The Privacy Shield app list shared with Windows and Linux (`Resources/Shared/privacy-apps.json`).
final class PrivacyAppListTests: XCTestCase {

    private var repoRoot: URL {
        VoiceLexicon.repoSharedDirectory
            .deletingLastPathComponent() // Resources
            .deletingLastPathComponent() // repo root
    }

    private var sharedFile: URL {
        VoiceLexicon.repoSharedDirectory.appendingPathComponent(PrivacyAppList.fileName)
    }

    private var windowsCopy: URL {
        repoRoot
            .appendingPathComponent("windows/resources/Shared", isDirectory: true)
            .appendingPathComponent(PrivacyAppList.fileName)
    }

    private func step(op: String, target: String? = nil) -> ActionStep {
        ActionStep(
            op: op, id: nil, x: op == "click" ? 100 : nil, y: op == "click" ? 100 : nil, end_x: nil, end_y: nil,
            dx: nil, dy: nil, text: nil, key: nil, keys: nil, target: target, url: nil, query: nil,
            script: nil, command: nil, ms: nil, label: nil, condition: nil, then_command: nil
        )
    }

    /// Rewrites both copies of the file from the built-in list when `BENSON_REGENERATE_SHARED_DATA=1`.
    func testRegenerateSharedPrivacyListWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["BENSON_REGENERATE_SHARED_DATA"] == "1" else {
            throw XCTSkip("Set BENSON_REGENERATE_SHARED_DATA=1 to rewrite Resources/Shared/privacy-apps.json")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var text = try XCTUnwrap(String(data: try encoder.encode(PrivacyAppList.builtIn), encoding: .utf8))
        text.append("\n")
        try text.write(to: sharedFile, atomically: true, encoding: .utf8)
        try text.write(to: windowsCopy, atomically: true, encoding: .utf8)
    }

    func testSharedFileMatchesBuiltInList() throws {
        let decoded = try XCTUnwrap(PrivacyAppList.decode(Data(contentsOf: sharedFile)), "privacy-apps.json must decode")
        XCTAssertEqual(
            decoded,
            PrivacyAppList.builtIn,
            "Resources/Shared/privacy-apps.json and PrivacyAppList.builtIn drifted. Change both, or run the regenerate test."
        )
        XCTAssertEqual(PrivacyAppList.loadFromDisk(), PrivacyAppList.builtIn, "The runtime loader must find the repo file in debug builds")
    }

    func testWindowsAndLinuxCopyIsIdentical() throws {
        XCTAssertEqual(
            try Data(contentsOf: windowsCopy),
            try Data(contentsOf: sharedFile),
            "windows/resources/Shared/privacy-apps.json must be a byte-for-byte copy of Resources/Shared/privacy-apps.json"
        )
    }

    /// Every shared entry and every macOS entry is in the list the Mac app actually uses.
    func testEffectiveMacListContainsEverySharedEntry() throws {
        let file = try XCTUnwrap(PrivacyAppList.decode(Data(contentsOf: sharedFile)))
        let mac = try XCTUnwrap(file.platforms[PrivacyAppList.macPlatformKey])
        let effective = Set(PrivacyAppPolicy.sensitiveBundlePrefixes)
        for entry in file.sensitiveApps + mac.sensitiveApps {
            XCTAssertTrue(effective.contains(entry.lowercased()), "\(entry) is missing from the Mac Privacy Shield list")
            XCTAssertTrue(
                PrivacyAppPolicy.isPrivacyBlocked(appName: entry, bundleID: "", userExcludedApps: []),
                "\(entry) is not blocked by name"
            )
            XCTAssertTrue(
                PrivacyAppPolicy.isPrivacyBlocked(appName: "", bundleID: entry, userExcludedApps: []),
                "\(entry) is not blocked as a bundle ID"
            )
        }
        for prompt in mac.systemPrompts {
            XCTAssertTrue(PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: prompt), "\(prompt) must stay hard-blocked")
        }
        // Windows and Linux system processes are not macOS bundle IDs.
        XCTAssertFalse(PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: "lsass"))
        XCTAssertFalse(PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: "pinentry"))
    }

    /// A broken or truncated file never shortens the list: the built-in entries always stay.
    func testBrokenFileFallsBackToBuiltInList() throws {
        XCTAssertNil(PrivacyAppList.decode(Data("not json".utf8)))
        XCTAssertNil(PrivacyAppList.decode(Data("{}".utf8)))
        var short = PrivacyAppList.builtIn
        short.sensitiveApps = ["1password"]
        XCTAssertNil(PrivacyAppList.decode(try JSONEncoder().encode(short)), "a file that drops most of the list is rejected")
        var future = PrivacyAppList.builtIn
        future.schemaVersion = 99
        XCTAssertNil(PrivacyAppList.decode(try JSONEncoder().encode(future)))

        var extra = PrivacyAppList.builtIn
        extra.sensitiveApps.append("Example Vault")
        let merged = PrivacyAppList.resolve([PrivacyAppList.builtIn, extra], platformKeys: [PrivacyAppList.macPlatformKey])
        XCTAssertTrue(merged.sensitiveApps.contains("example vault"), "a file can add entries")
        XCTAssertEqual(Set(merged.sensitiveApps).count, merged.sensitiveApps.count, "no repeats")
        for entry in PrivacyAppList.builtIn.sensitiveApps {
            XCTAssertTrue(merged.sensitiveApps.contains(entry))
        }
    }

    func testCryptoWalletsAreHidden() {
        for name in ["Ledger Live", "Trezor Suite", "Exodus", "Electrum", "Phantom", "Sparrow Wallet", "Bitcoin-Qt"] {
            XCTAssertTrue(PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: "", userExcludedApps: []), name)
            XCTAssertEqual(
                SafetyGate.evaluateRisk(for: step(op: "click"), targetAppName: name, excludedAppNames: [])?.hardBlocked,
                true,
                "clicking in \(name) must be hard-blocked"
            )
            XCTAssertEqual(
                SafetyGate.evaluateRisk(for: step(op: "open_app", target: name), excludedAppNames: [])?.hardBlocked,
                true,
                "opening \(name) must be hard-blocked"
            )
        }
        for bundleID in ["com.ledger.live", "io.trezor.trezorsuite", "com.exodus.wallet", "org.electrum.electrum"] {
            XCTAssertTrue(PrivacyAppPolicy.isPrivacyBlocked(appName: "", bundleID: bundleID, userExcludedApps: []), bundleID)
        }
        // Ordinary apps stay visible.
        for (name, bundleID) in [("Safari", "com.apple.Safari"), ("Notes", "com.apple.Notes"), ("Numbers", "com.apple.iWork.Numbers")] {
            XCTAssertFalse(PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bundleID, userExcludedApps: []), name)
        }
    }
}
