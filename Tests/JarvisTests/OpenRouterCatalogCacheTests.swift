import Foundation
import XCTest
@testable import JarvisCore

@MainActor
final class OpenRouterCatalogCacheTests: XCTestCase {
    private func response(_ id: String) -> Data {
        Data("""
        {"data":[
            {"id":"\(id)", "name":"Vision", "architecture":{"input_modalities":["image"],"output_modalities":["text"]},
             "supported_parameters":["tools"], "description":"unrelated metadata"},
            {"id":"text-only", "architecture":{"input_modalities":["text"],"output_modalities":["text"]}, "supported_parameters":["tools"]}
        ]}
        """.utf8)
    }

    func testCacheOnlyPersistsCompatibleIDsAndNamesAndKeepsLastGoodList() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("catalog.json")
        let first = try OpenRouterCatalog.updateCache(from: response("vendor/one"), at: url)
        XCTAssertEqual(first, [.init(id: "vendor/one", name: "Vision")])
        let stored = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: url))
        XCTAssertEqual(stored, [["id": "vendor/one", "name": "Vision"]])

        XCTAssertThrowsError(try OpenRouterCatalog.updateCache(from: Data("bad JSON".utf8), at: url))
        XCTAssertThrowsError(try OpenRouterCatalog.updateCache(from: response("vendor/one:batch"), at: url))
        let offline = await OpenRouterCatalog.cachedModels(at: url)
        XCTAssertEqual(offline, first)

        let refreshed = try OpenRouterCatalog.updateCache(from: response("vendor/two"), at: url)
        let latest = await OpenRouterCatalog.cachedModels(at: url)
        XCTAssertEqual(latest, refreshed)
        XCTAssertEqual(latest.first?.id, "vendor/two")
    }

    func testMissingCorruptAndDuplicateCachesAreIgnoredAndWriteFailureStillReturnsLiveModels() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let missing = await OpenRouterCatalog.cachedModels(at: url)
        XCTAssertTrue(missing.isEmpty)
        for content in ["{", #"[{"id":"a","name":"A"},{"id":"a","name":"B"}]"#] {
            try Data(content.utf8).write(to: url)
            let invalid = await OpenRouterCatalog.cachedModels(at: url)
            XCTAssertTrue(invalid.isEmpty)
        }
        let live = try OpenRouterCatalog.updateCache(from: response("vendor/live"), at: url.appendingPathComponent("invalid"))
        XCTAssertEqual(live.first?.id, "vendor/live")
    }

    func testPricesAreKeptSoThePickerLooksTheSameOffline() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let live = try OpenRouterCatalog.updateCache(from: Data("""
        {"data":[
            {"id":"vendor/paid", "name":"Paid", "architecture":{"input_modalities":["image"],"output_modalities":["text"]},
             "supported_parameters":["tools"], "pricing":{"prompt":"0.0000001","completion":"0.0000005"}},
            {"id":"vendor/free", "name":"Free one", "architecture":{"input_modalities":["image"],"output_modalities":["text"]},
             "supported_parameters":["tools"], "pricing":{"prompt":"0","completion":"0"}}
        ]}
        """.utf8), at: url)
        let offline = await OpenRouterCatalog.cachedModels(at: url)
        XCTAssertEqual(offline, live)
        XCTAssertEqual(offline.map(\.chatPriceLabel), ["Free", "$0.10/$0.50 /M"])
    }
}
