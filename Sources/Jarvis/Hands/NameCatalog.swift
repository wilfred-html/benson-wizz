import CoreServices
import Foundation

/// What a spoken name can mean on this Mac: installed apps, well-known sites, and the sites this user opens.
public enum NameCatalog {

    // MARK: - Sites

    /// Sites asked for by name, besides the ones `WakeAndSTTManager.resolveSiteOrAppTarget` opens instantly. An
    /// installed app with the same name comes first.
    static let moreSites: [(name: String, url: String)] = [
        ("Pinterest", "https://www.pinterest.com"), ("eBay", "https://www.ebay.com"), ("Etsy", "https://www.etsy.com"),
        ("Quora", "https://www.quora.com"), ("Medium", "https://medium.com"), ("Substack", "https://substack.com"),
        ("Hulu", "https://www.hulu.com"), ("Canva", "https://www.canva.com"), ("Duolingo", "https://www.duolingo.com"),
        ("Kaggle", "https://www.kaggle.com"), ("Imgur", "https://imgur.com"), ("Tumblr", "https://www.tumblr.com"),
        ("TikTok", "https://www.tiktok.com"), ("Supabase", "https://supabase.com"), ("Hacker News", "https://news.ycombinator.com"),
        ("Airbnb", "https://www.airbnb.com"), ("IMDb", "https://www.imdb.com"), ("Replit", "https://replit.com"),
        ("Behance", "https://www.behance.net"), ("Dribbble", "https://dribbble.com"), ("Facebook", "https://www.facebook.com"),
        ("Bluesky", "https://bsky.app"), ("Stack Overflow", "https://stackoverflow.com"), ("Hugging Face", "https://huggingface.co"),
        ("Product Hunt", "https://www.producthunt.com"), ("Gemini", "https://gemini.google.com"), ("Perplexity", "https://www.perplexity.ai"),
        ("Google Maps", "https://maps.google.com"), ("Google Photos", "https://photos.google.com"), ("Google Translate", "https://translate.google.com")
    ]
    /// Names of the instant sites, spelled the way they are written.
    static let instantSites = [
        "X", "Twitter", "YouTube", "Gmail", "GitHub", "Reddit", "LinkedIn", "ChatGPT", "Claude", "Google", "Google Calendar",
        "CrazyGames", "Twitch", "Netflix", "Amazon", "Instagram", "Wikipedia", "Linear", "Vercel", "Stripe", "Google Docs",
        "Google Drive", "Google Sheets"
    ]

    static func sites(opened: [String: Double]) -> [NamedThing] {
        var out: [NamedThing] = []
        var hosts: Set<String> = []
        let most = opened.values.max() ?? 0
        func add(_ name: String, _ url: String) {
            let host = host(of: url)
            let count = opened[host] ?? 0
            hosts.insert(host)
            out.append(NamedThing(name: name, place: count > 0 ? .mine : .knownSite, target: .site(url), habit: most > 0 ? count / most : 0))
        }
        for name in instantSites {
            if case .url(let url, _)? = WakeAndSTTManager.resolveSiteOrAppTarget(for: name) { add(name, url) }
        }
        for site in moreSites { add(site.name, site.url) }
        // Sites with no name here go by their address: "example.dev" is "example".
        for (host, count) in opened where !hosts.contains(host) {
            for name in NameMatcher.names(in: host) where name != host {
                out.append(NamedThing(name: name, shown: host, place: .mine, target: .site("https://\(host)"), habit: most > 0 ? count / most : 0))
            }
        }
        return out
    }

    static func host(of url: String) -> String {
        let host = (URL(string: url)?.host ?? "").lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    // MARK: - Installed apps

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var apps: [NamedThing] = []
        private var readAt = -Double.infinity

        func apps(maxAge: Double, read: () -> [NamedThing]) -> [NamedThing] {
            let now = ProcessInfo.processInfo.systemUptime
            if let fresh = lock.withLock({ now - readAt < maxAge ? apps : nil }) { return fresh }
            let list = read()
            lock.withLock { apps = list; readAt = now }
            return list
        }
    }
    private static let cache = Cache()

    /// Every app in the Applications folders. How much each is used comes from macOS's own record (Spotlight): Benson
    /// keeps none. Read off the main thread, then kept for five minutes.
    static func installedApps(excluding hidden: Set<String> = [], privacyShieldEnabled: Bool = true) -> [NamedThing] {
        cache.apps(maxAge: 300) {
            let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
            let roots = ["/Applications", "/System/Applications"].map { URL(fileURLWithPath: $0, isDirectory: true) } + [home]
            return withHabits(appURLs(in: roots).map { ($0, use(of: $0)) })
        }.filter { thing in
            !privacyShieldEnabled || !PrivacyAppPolicy.isPrivacyBlocked(appName: thing.name, bundleID: "", userExcludedApps: hidden)
        }
    }

    /// Apps in `roots` and one folder below ("Utilities", "Adobe ...").
    static func appURLs(in roots: [URL]) -> [URL] {
        let fm = FileManager.default
        func entries(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        }
        var out: [URL] = []
        for entry in roots.flatMap(entries) {
            if entry.pathExtension.lowercased() == "app" {
                out.append(entry)
            } else if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                out += entries(entry).filter { $0.pathExtension.lowercased() == "app" }
            }
        }
        return out
    }

    private static func use(of url: URL) -> (count: Int, lastUsed: Date?) {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return (0, nil) }
        let count = (MDItemCopyAttribute(item, "kMDItemUseCount" as CFString) as? NSNumber)?.intValue ?? 0
        return (count, MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date)
    }

    /// The apps used most in the last month get a habit of 1 down to 0.05, the rest none.
    static func withHabits(_ apps: [(url: URL, use: (count: Int, lastUsed: Date?))], now: Date = Date()) -> [NamedThing] {
        let used = apps.filter { $0.use.count > 0 && ($0.use.lastUsed.map { now.timeIntervalSince($0) < 30 * 86_400 } ?? false) }
            .sorted { $0.use.count > $1.use.count }
            .prefix(20)
        var habit: [URL: Double] = [:]
        for (rank, app) in used.enumerated() { habit[app.url] = 1 - Double(rank) / 20 }
        return apps.map { app in
            let name = app.url.deletingPathExtension().lastPathComponent
            return NamedThing(name: name, place: .mine, target: .app(name), habit: habit[app.url] ?? 0)
        }
    }

    // MARK: - What is on screen

    /// Roles that lead somewhere when pressed. A switch or a text field is never pressed for a name.
    static let leadsSomewhere: Set<String> = ["link", "button", "tab", "radiobutton", "row", "cell", "menuitem", "listitem", "treeitem", "option"]

    /// The names in every label on screen, and in the addresses its links go to.
    static func onScreen(_ elements: [AXNodeSnapshot], addresses: [Int: String] = [:]) -> [NamedThing] {
        var out: [NamedThing] = []
        for element in elements where element.isEnabled != false && leadsSomewhere.contains(TargetResolver.normalizedRole(element.role)) {
            let texts = [element.title] + (addresses[element.id].map { [$0] } ?? [])
            var seen: Set<String> = []
            for name in texts.flatMap(NameMatcher.names(in:)) where seen.insert(NameMatcher.joined(name)).inserted {
                out.append(NamedThing(name: name, shown: element.title.isEmpty ? name : element.title, place: .onScreen, target: .element(id: element.id)))
            }
        }
        return out
    }

    /// Open tabs, by site and by title.
    static func tabs(_ tabs: [(title: String, url: String)]) -> [NamedThing] {
        tabs.flatMap { tab -> [NamedThing] in
            let host = host(of: tab.url)
            guard !host.isEmpty else { return [] }
            let titles = tab.title.components(separatedBy: CharacterSet(charactersIn: "|·—–")).flatMap { $0.components(separatedBy: " - ") }
            return (NameMatcher.names(in: host).filter { $0 != host } + titles.flatMap(NameMatcher.names(in:))).map {
                NamedThing(name: $0, shown: tab.title.isEmpty ? host : tab.title, place: .tab, target: .tab(tab.title.isEmpty ? host : tab.title))
            }
        }
    }

    // MARK: - For the model

    /// "Krita (app), critter.example (site)": what a name that was not found sounds like.
    static func list(_ things: [NamedThing]) -> String {
        things.map { thing in
            let kind: String
            switch thing.target {
            case .element: kind = "on screen"
            case .tab: kind = "open tab"
            case .app: kind = "app"
            case .site: kind = "site"
            }
            return "\"\(thing.shown.prefix(60))\" (\(kind))"
        }.joined(separator: ", ")
    }

    static func notFound(_ heard: String, closest: [NamedThing]) -> String {
        "NOTHING IS CALLED \"\(heard.prefix(60))\". It sounds like: \(list(closest))."
    }
}

/// How often each site was opened through Benson, so a tie goes to one the user knows. Only the site's address and a
/// count, on this Mac, never sent anywhere; hidden sites, banks and password managers are left out.
public enum OpenedSites {
    static let key = "jarvis.openedSites"
    static let maxSites = 60

    static func all(_ defaults: UserDefaults = .standard) -> [String: Double] {
        (defaults.dictionary(forKey: key) as? [String: Double]) ?? [:]
    }

    static func record(_ url: String, isHidden: Bool, defaults: UserDefaults = .standard) {
        let host = NameCatalog.host(of: url)
        guard !isHidden, !host.isEmpty, host.contains("."), host.rangeOfCharacter(from: .letters) != nil else { return }
        var sites = all(defaults)
        // Older visits fade, so a habit that ended stops counting.
        for (name, count) in sites { sites[name] = count * 0.99 }
        sites[host, default: 0] += 1
        if sites.count > maxSites {
            for name in sites.sorted(by: { $0.value < $1.value }).prefix(sites.count - maxSites).map(\.key) where name != host { sites[name] = nil }
        }
        defaults.set(sites, forKey: key)
    }
}
