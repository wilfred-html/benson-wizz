import Foundation
import XCTest
@testable import JarvisCore

/// Misheard names: compared by sound with things that exist, on screen first.
final class NameMatcherTests: XCTestCase {

    private func app(_ name: String, habit: Double = 0) -> NamedThing { .init(name: name, place: .mine, target: .app(name), habit: habit) }
    private func site(_ name: String, habit: Double = 0) -> NamedThing {
        .init(name: name, place: habit > 0 ? .mine : .knownSite, target: .site(name), habit: habit)
    }
    private func element(_ id: Int, _ role: String, _ title: String) -> AXNodeSnapshot {
        AXNodeSnapshot(id: id, role: role, title: title, value: nil, x: 0, y: id * 20, w: 100, h: 20)
    }
    private func winner(_ verdict: NameMatcher.Verdict) -> String? {
        if case .one(let thing) = verdict { return thing.shown }
        return nil
    }

    // MARK: - Sound

    func testSoundAlikesAndNotAlikes() {
        for (a, b) in [("eggs", "X"), ("critter", "Krita"), ("clawed", "Claude"), ("Canvero Works", "kenveroworks"), ("recast", "Raycast"), ("be hands", "Behance")] {
            XCTAssertGreaterThan(SoundMatch.likeness(heard: a, name: b), 0.7, "\(a) / \(b)")
        }
        for (a, b) in [("eggs", "Etsy"), ("menu", "Miro"), ("door", "Docker"), ("settings", "Slack"), ("page", "Pages app store")] {
            XCTAssertLessThan(SoundMatch.likeness(heard: a, name: b), 0.7, "\(a) / \(b)")
        }
    }

    func testLikenessWorksBothWaysAndNeverFails() {
        for (a, b) in [("eggs", "X"), ("Krita", "critter"), ("", "X"), ("日本", "X"), ("a", "b"), ("Anaïs", "Anais")] {
            let there = SoundMatch.likeness(heard: a, name: b), back = SoundMatch.likeness(heard: b, name: a)
            XCTAssertEqual(there, back, accuracy: 0.0001)
            XCTAssertTrue((0...1).contains(there))
        }
        XCTAssertEqual(SoundMatch.likeness(heard: "Anais", name: "Anaïs"), 1)
    }

    // MARK: - Choosing

    func testAnExactNameWins() {
        XCTAssertEqual(winner(NameMatcher.match("eggs", among: [site("X", habit: 1), app("Eggs")])), "Eggs", "A real app called Eggs")
        XCTAssertEqual(winner(NameMatcher.match("eggs", among: [site("X", habit: 1), site("Etsy")])), "X")
    }

    func testHabitsBreakATieAndNothingMore() {
        let tie = [app("Krita"), app("Kreeta")]
        XCTAssertNil(winner(NameMatcher.match("critter", among: tie)))
        // A much closer name beats a habit.
        XCTAssertEqual(winner(NameMatcher.match("figma", among: [app("Figma"), app("Sigma", habit: 1)])), "Figma")
    }

    func testWhatIsOnScreenComesFirst() {
        let link = NamedThing(name: "kenveroworks", shown: "github.com/kenveroworks", place: .onScreen, target: .element(id: 7))
        let verdict = NameMatcher.match("Canvero Works", among: [link, app("Convert"), site("Canva")])
        XCTAssertEqual(verdict, .one(link))
    }

    func testTwoAlikeOnScreenAreNotGuessedBetween() {
        let verdict = NameMatcher.match("Peter Botha", among: NameCatalog.onScreen([element(1, "link", "Pieter Botha"), element(2, "link", "Peter Bothma")]))
        guard case .several(let things) = verdict else { return XCTFail("\(verdict)") }
        XCTAssertEqual(things.map(\.shown), ["Pieter Botha", "Peter Bothma"])
    }

    func testAnExactNameOnScreenBeatsALookAlike() {
        let things = NameCatalog.onScreen([element(1, "link", "Jordan Weiss"), element(2, "link", "Jürgen Weiss")])
        XCTAssertEqual(winner(NameMatcher.match("Jurgen Weiss", among: things)), "Jürgen Weiss")
    }

    func testAnAppDoesNotWinBecauseTwoLinksAreClose() {
        let things = NameCatalog.onScreen([element(1, "link", "Hoka"), element(2, "link", "Hockey")]) + [app("Docker")]
        guard case .several(let close) = NameMatcher.match("Hocker", among: things) else { return XCTFail("Docker sounds no closer") }
        XCTAssertEqual(close.first?.shown, "Hoka")
    }

    func testOnlyAPlainOpenCommandIsAName() {
        XCTAssertEqual(Tier0Phrases.namedTarget(fromCommand: "Open critter."), "critter")
        XCTAssertEqual(Tier0Phrases.namedTarget(fromCommand: "go to Canvero Works please"), "Canvero Works")
        for longer in ["open Notes and write a list", "click critter", "search for eggs", "open the file about sharks in the sea"] {
            XCTAssertNil(Tier0Phrases.namedTarget(fromCommand: longer), longer)
        }
    }

    func testAnOrdinaryWordAfterTheStaysOne() {
        let things = [app("Contacts"), app("Menu Bar X"), app("Finder")]
        XCTAssertEqual(NameMatcher.match("comments", among: things, withArticle: true), .none)
        XCTAssertEqual(winner(NameMatcher.match("Contacts", among: things, withArticle: true)), "Contacts")
    }

    // MARK: - The names in a label

    func testNamesInsideAddressesAndHandles() {
        XCTAssertTrue(NameMatcher.names(in: "github.com/kenveroworks").contains("kenveroworks"))
        XCTAssertTrue(NameMatcher.names(in: "@tanyabuilds").contains("tanyabuilds"))
        XCTAssertTrue(NameMatcher.names(in: "https://www.qorvane.io/about?ref=1").contains("qorvane"))
        XCTAssertTrue(NameMatcher.names(in: "Sponsored by Marlow Finch and friends, 3 repositories").contains("Marlow Finch"))
        XCTAssertFalse(NameMatcher.names(in: "https://www.qorvane.io/about").contains("www"))
        XCTAssertEqual(NameMatcher.names(in: "  "), [])
        XCTAssertFalse(NameMatcher.isAddress("etc."))
        XCTAssertFalse(NameMatcher.isAddress("3.5"))
    }

    /// The owner's case: a link with three parts was only ever kept whole, so its name could not match.
    func testTheSnapperKnowsTheNameInAShortAddress() {
        let entities = ScreenEntitySnapper.extractEntities(axTitles: ["github.com/kenveroworks", "Sponsors"])
        XCTAssertTrue(entities.contains("kenveroworks"), "\(entities)")
        XCTAssertEqual(ScreenEntitySnapper.snap("Go to Canvero Works.", entities: entities).text, "Go to kenveroworks.")
    }

    func testLinksAreKnownByWhereTheyLead() {
        let page = [element(1, "AXLink", "Read more"), element(2, "AXTextField", "qorvane"), element(3, "AXLink", "Careers")]
        XCTAssertNil(winner(NameMatcher.match("Corvain", among: NameCatalog.onScreen(page))), "A text field is not somewhere to go")
        let found = NameMatcher.match("Corvain", among: NameCatalog.onScreen(page, addresses: [1: "https://www.qorvane.io/about"]))
        guard case .one(let thing) = found else { return XCTFail("\(found)") }
        XCTAssertEqual(thing.target, .element(id: 1))
        XCTAssertEqual(thing.shown, "Read more")
    }

    // MARK: - What exists

    func testKnownSitesLeadSomewhereSafe() {
        let sites = NameCatalog.sites(opened: ["x.com": 4, "example.dev": 2])
        for thing in sites {
            guard case .site(let url) = thing.target else { return XCTFail() }
            XCTAssertTrue(WebSearchEngine.isSafePublicHTTPURL(URL(string: url)!), url)
        }
        XCTAssertEqual(sites.first { $0.name == "X" }?.place, .mine)
        XCTAssertEqual(sites.first { $0.name == "X" }?.habit, 1)
        XCTAssertEqual(sites.first { $0.name == "example" }?.target, .site("https://example.dev"))
        XCTAssertEqual(sites.first { $0.name == "Etsy" }?.place, .knownSite)
        XCTAssertEqual(sites.filter { NameCatalog.instantSites.contains($0.name) }.count, NameCatalog.instantSites.count)
    }

    func testHabitsComeFromRecentUse() {
        let now = Date()
        let apps = NameCatalog.withHabits([
            (URL(fileURLWithPath: "/Applications/Old.app"), (900, now.addingTimeInterval(-90 * 86_400))),
            (URL(fileURLWithPath: "/Applications/Daily.app"), (300, now)),
            (URL(fileURLWithPath: "/Applications/Weekly.app"), (40, now.addingTimeInterval(-86_400))),
            (URL(fileURLWithPath: "/Applications/Never.app"), (0, nil))
        ], now: now)
        let habit = Dictionary(uniqueKeysWithValues: apps.map { ($0.name, $0.habit) })
        XCTAssertEqual(habit["Daily"], 1)
        XCTAssertEqual(habit["Weekly"], 0.95)
        XCTAssertEqual(habit["Old"], 0)
        XCTAssertEqual(habit["Never"], 0)
    }

    func testOpenedSitesKeepTheAddressAndACountOnly() throws {
        let name = "NameMatcherTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        OpenedSites.record("https://www.example.dev/private/page?q=secret", isHidden: false, defaults: defaults)
        OpenedSites.record("https://example.dev/other", isHidden: false, defaults: defaults)
        OpenedSites.record("https://bank.example", isHidden: true, defaults: defaults)
        OpenedSites.record("http://127.0.0.1:9222", isHidden: false, defaults: defaults)
        XCTAssertEqual(Array(OpenedSites.all(defaults).keys), ["example.dev"])
        XCTAssertEqual(try XCTUnwrap(OpenedSites.all(defaults)["example.dev"]), 1.99, accuracy: 0.001)
        for i in 0..<80 { OpenedSites.record("https://site\(i).example", isHidden: false, defaults: defaults) }
        XCTAssertEqual(OpenedSites.all(defaults).count, OpenedSites.maxSites)
    }

    func testTheModelIsToldWhatItSoundsLike() {
        let note = NameCatalog.notFound("critter", closest: [app("Krita"), site("Twitter")])
        XCTAssertEqual(note, "NOTHING IS CALLED \"critter\". It sounds like: \"Krita\" (app), \"Twitter\" (site).")
    }

    // MARK: - The spoken test (scripts/stt_eval/names.py), from the text Parakeet v2 heard

    private struct Spoken: Decodable {
        struct World: Decodable { let apps: [String]; let sites: [String]; let habits: [String] }
        struct Case: Decodable { let kind, name, target, half, accent, heard: String; let screen: [String]? }
        let world: World
        let cases: [Case]
    }

    private struct Tally { var n = 0, before = 0, after = 0, named = 0, wrong = 0 }

    func testSpokenNames() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let spoken = try JSONDecoder().decode(Spoken.self, from: Data(contentsOf: repo.appendingPathComponent("scripts/stt_eval/names_heard.json")))
        let details = ProcessInfo.processInfo.environment["BENSON_NAMES_DETAILS"] == "1"
        let habits = Set(spoken.world.habits)
        let known = spoken.world.apps.map { app($0, habit: habits.contains($0) ? 1 : 0) } + spoken.world.sites.map { site($0, habit: habits.contains($0) ? 1 : 0) }
        // Ordinary sentences are said in front of every test screen at once: the hardest place to leave them alone.
        let everything = spoken.cases.compactMap(\.screen).flatMap { $0 }

        func things(_ labels: [String]) -> [NamedThing] {
            var addresses: [Int: String] = [:]
            let elements = labels.enumerated().map { index, label -> AXNodeSnapshot in
                let parts = label.components(separatedBy: " -> ")
                if parts.count > 1 { addresses[index] = parts[1] }
                return element(index, "link", parts[0])
            }
            return NameCatalog.onScreen(elements, addresses: addresses)
        }

        var tally: [String: Tally] = [:]
        for c in spoken.cases {
            let key = "\(c.kind) \(c.half)"
            tally[key, default: Tally()].n += 1
            // As the app does it: a plain "open <name>" goes to the matcher as heard, other text to the snapper.
            let labels = c.screen ?? (c.kind == "ordinary" ? everything : [])
            let text = labels.isEmpty || Tier0Phrases.namedTarget(fromCommand: c.heard) != nil ? c.heard
                : ScreenEntitySnapper.snap(c.heard, entities: ScreenEntitySnapper.extractEntities(axTitles: labels.map { $0.components(separatedBy: " -> ")[0] }, maxEntities: 240)).text
            if c.kind == "ordinary" {
                if NameMatcher.joined(text) != NameMatcher.joined(c.heard) {
                    tally[key]?.wrong += 1
                    if details { print("names: changed \(c.heard) -> \(text)") }
                    continue
                }
            } else if NameMatcher.joined(c.heard).hasSuffix(NameMatcher.joined(c.name)) {
                tally[key]?.before += 1
            }
            guard let target = Tier0Phrases.namedTarget(fromCommand: text) else { continue }
            let withArticle = [" the ", " my ", " a ", " an "].contains { text.lowercased().contains($0 + target.lowercased()) }
            let verdict = NameMatcher.match(target, among: things(labels) + known, withArticle: withArticle)
            func isRight(_ thing: NamedThing) -> Bool {
                if case .element(let id) = thing.target { return labels[id] == c.target }
                return thing.name == c.target
            }
            switch verdict {
            case .one(let thing) where isRight(thing): tally[key]?.after += 1
            case .one(let thing):
                tally[key]?.wrong += 1
                if details { print("names: wrong \(key) \(c.heard) -> \(thing.shown), not \(c.target)") }
            case .none, .several:
                if verdict.closest.contains(where: isRight) { tally[key]?.named += 1 }
                if details, c.kind != "ordinary" { print("names: unsure \(key) \(c.heard) -> \(verdict.closest.map(\.shown)), \(c.target)") }
            }
        }
        for key in tally.keys.sorted() {
            let t = tally[key]!
            print("names: \(key): \(t.n) said, heard right \(t.before), opened right \(t.after), named to the model \(t.named), wrong \(t.wrong)")
        }
        for half in ["tune", "held"] {
            for kind in ["app", "site"] {
                let t = try XCTUnwrap(tally["\(kind) \(half)"])
                XCTAssertGreaterThanOrEqual(Double(t.after) / Double(t.n), 0.9, "\(kind) \(half)")
                XCTAssertEqual(t.wrong, 0, "\(kind) \(half)")
            }
            XCTAssertEqual(tally["ordinary \(half)"]?.wrong, 0)
        }
    }
}
