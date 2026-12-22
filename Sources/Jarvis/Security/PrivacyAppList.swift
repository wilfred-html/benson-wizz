import Foundation

/// The apps Privacy Shield hides (password managers, authenticators, private messengers and mail,
/// keyrings, crypto wallets), the sites it hides (bank, payment and password manager sites) and the
/// system security prompts Benson never reads or drives.
///
/// The source of truth is `Resources/Shared/privacy-apps.json`, the same file the Windows and Linux
/// apps load, so the three lists stop drifting. `builtIn` is the same data compiled in; a test
/// asserts the two are identical. The list in use is the built-in one plus anything the file adds,
/// so a missing or broken file can never shorten it.
public struct PrivacyAppList: Codable, Equatable, Sendable {

    public struct Platform: Codable, Equatable, Sendable {
        /// System security prompts and processes that are never read or driven, even with Privacy
        /// Shield off. Matched exactly (bundle IDs on macOS, process names on Windows and Linux).
        public var systemPrompts: [String]
        /// Additions to the shared Privacy Shield list that only make sense on this platform.
        public var sensitiveApps: [String]
    }

    public var schemaVersion: Int
    public var comment: String
    /// Shared by every platform. Lowercase app names, process names and bundle IDs, matched exactly
    /// or as a prefix followed by ".", "-" or a space.
    public var sensitiveApps: [String]
    /// Keyed by "mac", "windows" and "linux".
    public var platforms: [String: Platform]
    /// Shared by every platform. Lowercase hostnames of password manager vaults, banks, payment services and
    /// crypto exchanges. A site matches that host and its subdomains (see `SensitiveSites`), and a browser
    /// tab showing one is treated like a hidden app.
    public var sensitiveSites: [String]

    public init(
        schemaVersion: Int,
        comment: String,
        sensitiveApps: [String],
        platforms: [String: Platform],
        sensitiveSites: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.comment = comment
        self.sensitiveApps = sensitiveApps
        self.platforms = platforms
        self.sensitiveSites = sensitiveSites
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, comment, sensitiveApps, platforms, sensitiveSites
    }

    /// A file written before sites existed still loads (with no sites of its own).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        comment = try c.decode(String.self, forKey: .comment)
        sensitiveApps = try c.decode([String].self, forKey: .sensitiveApps)
        platforms = try c.decode([String: Platform].self, forKey: .platforms)
        sensitiveSites = try c.decodeIfPresent([String].self, forKey: .sensitiveSites) ?? []
    }

    public static let fileName = "privacy-apps.json"
    public static let macPlatformKey = "mac"

    /// Decodes the list, rejecting a newer schema, missing fields or a list too short to be real.
    public static func decode(_ data: Data) -> PrivacyAppList? {
        guard let list = try? JSONDecoder().decode(PrivacyAppList.self, from: data),
              list.schemaVersion == builtIn.schemaVersion,
              list.isUsable else {
            return nil
        }
        return list
    }

    /// A file that drops most of the list or the macOS prompts is treated as broken.
    public var isUsable: Bool {
        sensitiveApps.count >= 20 && !(platforms[Self.macPlatformKey]?.systemPrompts.isEmpty ?? true)
    }

    public static func loadFromDisk() -> PrivacyAppList? {
        for dir in VoiceLexicon.sharedResourceDirectories() {
            let url = dir.appendingPathComponent(fileName)
            if let data = try? Data(contentsOf: url), let list = decode(data) {
                return list
            }
        }
        return nil
    }

    // MARK: - Effective lists

    /// The lists one platform uses: the shared entries plus that platform's section.
    public struct Resolved: Sendable, Equatable {
        /// Privacy Shield entries, in file order, lowercase and without repeats.
        public let sensitiveApps: [String]
        /// System prompts, lowercase.
        public let systemPrompts: Set<String>
        /// Sensitive site hosts, in file order, lowercase and without repeats.
        public let sensitiveSites: [String]
    }

    /// The shared entries plus the sections for `platformKeys`, from both lists given.
    public static func resolve(_ lists: [PrivacyAppList], platformKeys: [String]) -> Resolved {
        var seen = Set<String>()
        var sensitive: [String] = []
        var prompts = Set<String>()
        var seenSites = Set<String>()
        var sites: [String] = []
        func add(_ raw: String) {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !token.isEmpty, seen.insert(token).inserted else { return }
            sensitive.append(token)
        }
        for list in lists {
            list.sensitiveApps.forEach(add)
            for raw in list.sensitiveSites {
                guard let host = SensitiveSites.normalizedHost(raw), seenSites.insert(host).inserted else { continue }
                sites.append(host)
            }
            for key in platformKeys {
                guard let section = list.platforms[key] else { continue }
                section.sensitiveApps.forEach(add)
                for raw in section.systemPrompts {
                    let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !token.isEmpty { prompts.insert(token) }
                }
            }
        }
        return Resolved(sensitiveApps: sensitive, systemPrompts: prompts, sensitiveSites: sites)
    }

    /// The macOS lists in use: built-in first, then anything the shared file adds.
    public static let active: Resolved = {
        var lists = [builtIn]
        if let file = loadFromDisk(), file != builtIn {
            lists.append(file)
        }
        return resolve(lists, platformKeys: [macPlatformKey])
    }()

    // MARK: - Built-in data (must equal Resources/Shared/privacy-apps.json)

    public static let builtIn = PrivacyAppList(
        schemaVersion: 1,
        comment: "Apps and sites Privacy Shield hides from screenshots, the accessibility tree, OCR and Benson's hands on every platform, and the system security prompts each platform never reads or drives (even with Privacy Shield off). App entries are lowercase; an entry matches an app name, process name or bundle ID exactly, or as a prefix followed by '.', '-' or a space. Site entries (sensitiveSites) are lowercase hostnames of bank, payment and password manager sites; one matches that host and its subdomains, and a browser tab showing one is treated like a hidden app. Loaded by the macOS app (Resources/Shared) and the shared Windows and Linux core (windows/resources/Shared, kept identical by a test). Each app also compiles in the same list, so a missing or broken file never shortens it.",
        sensitiveApps: [
            "com.apple.securityagent", "com.apple.localauthentication.uiagent",
            "com.apple.coreservicesuiagent", "com.apple.passwords", "com.apple.keychainaccess", "passwords",
            "keychain access", "1password", "1password7", "1password8", "onepassword", "com.1password",
            "com.agilebits.onepassword", "com.agilebits.onepassword4", "com.agilebits.onepassword7",
            "bitwarden", "com.bitwarden", "keepass", "keepass2", "keepassxc", "org.keepassxc", "dashlane",
            "com.dashlane", "lastpass", "com.lastpass", "protonpass", "proton pass", "me.proton.pass",
            "ch.protonmail.pass", "protonmail", "proton mail", "ch.protonmail", "me.proton.mail", "tutanota",
            "tuta", "de.tutao.tutanota", "enpass", "in.sinew.enpass", "roboform", "com.siber.roboform",
            "nordpass", "com.nordpass", "keeper", "keeperpasswordmanager", "com.callpod.keeper",
            "icloudpasswords", "icloud passwords", "authy", "com.authy", "com.twilio.authy", "ente_auth",
            "ente auth", "io.ente.auth", "yubico authenticator", "com.yubico.yubioath", "pwsafe",
            "passwordsafe", "strongbox", "com.strongboxsafe", "macpass", "com.hicknhacksoftware.macpass",
            "secrets", "com.outercorner.secrets", "signal", "org.whispersystems.signal-desktop",
            "ledger live", "com.ledger.live", "trezor suite", "io.trezor.trezorsuite", "exodus",
            "com.exodus", "phantom", "app.phantom", "electrum", "org.electrum", "keeper password manager",
            "seahorse", "org.gnome.seahorse", "kwalletmanager", "kwalletmanager5", "org.kde.kwalletmanager",
            "com.bitwarden.desktop", "ledger-live", "trezor-suite", "bitcoin core", "bitcoin-qt",
            "org.bitcoincore.bitcoin-qt", "org.bitcoinfoundation.bitcoin-qt", "sparrow wallet",
            "com.sparrowwallet.sparrow", "wasabi wallet", "wassabee", "atomic wallet", "monero-wallet-gui"
        ],
        platforms: [
            "mac": Platform(
                systemPrompts: [
                    "com.apple.securityagent", "com.apple.localauthentication.uiagent",
                    "com.apple.coreservicesuiagent", "com.apple.keychainaccess"
                ],
                sensitiveApps: []
            ),
            "windows": Platform(
                systemPrompts: [
                    "consent", "credentialuibroker", "lockapp", "logonui", "winlogon", "sechealthui",
                    "securityhealthsystray", "securityhealthservice", "smartscreen", "pickerhost",
                    "windows security", "useraccountcontrolsettings", "bioenrollmenthost", "lsass", "lsaiso",
                    "regedit", "taskmgr", "mmc"
                ],
                sensitiveApps: [
                    "consent", "credentialuibroker", "lockapp", "logonui", "winlogon", "sechealthui",
                    "smartscreen", "securityhealthsystray"
                ]
            ),
            "linux": Platform(
                systemPrompts: [
                    "gcr-prompter", "gcr4-ssh-askpass", "polkit-gnome-authentication-agent-1",
                    "polkit-kde-authentication-agent-1", "polkit-mate-authentication-agent-1", "lxpolkit",
                    "xfce-polkit", "pinentry", "pinentry-gnome3", "pinentry-gtk-2", "pinentry-qt", "ksshaskpass",
                    "ssh-askpass"
                ],
                sensitiveApps: []
            )
        ],
        sensitiveSites: [
            // Password manager web vaults
            "1password.com", "1password.ca", "1password.eu", "bitwarden.com", "bitwarden.eu", "lastpass.com",
            "dashlane.com", "keepersecurity.com", "keepersecurity.eu", "nordpass.com", "pass.proton.me",
            "roboform.com", "passwords.google.com", "vault.zoho.com",
            // Banks, cards and payments
            "chase.com", "bankofamerica.com",
            "wellsfargo.com", "citi.com", "citibank.com", "capitalone.com", "usbank.com", "pnc.com", "schwab.com",
            "fidelity.com", "vanguard.com", "americanexpress.com", "discover.com", "ally.com", "sofi.com",
            "chime.com", "usaa.com", "navyfederal.org", "truist.com", "tdbank.com", "citizensbank.com",
            "regions.com", "key.com", "53.com", "huntington.com", "synchrony.com", "mysynchrony.com", "marcus.com",
            "etrade.com", "robinhood.com", "merrilledge.com", "ml.com", "betterment.com", "wealthfront.com",
            "paypal.com", "venmo.com", "cash.app", "wise.com", "revolut.com", "monzo.com", "barclays.co.uk",
            "hsbc.com", "hsbc.co.uk", "lloydsbank.com", "lloydsbank.co.uk", "natwest.com", "santander.co.uk",
            "nationwide.co.uk", "halifax.co.uk", "halifax-online.co.uk", "tsb.co.uk", "starlingbank.com",
            "firstdirect.com", "virginmoney.com", "rbs.co.uk", "bankofscotland.co.uk", "n26.com", "bunq.com",
            "deutsche-bank.de", "commerzbank.de", "sparkasse.de", "ing.nl", "ing.de", "abnamro.nl", "rabobank.nl",
            "rbcroyalbank.com", "td.com", "scotiabank.com", "bmo.com", "cibc.com", "tangerine.ca", "desjardins.com",
            "commbank.com.au", "westpac.com.au", "anz.com", "anz.com.au", "nab.com.au", "onlinesbi.sbi",
            "hdfcbank.com", "icicibank.com", "axisbank.com", "mufg.jp", "smbc.co.jp", "mizuhobank.co.jp",
            "jp-bank.japanpost.jp", "emiratesnbd.com", "alrajhibank.com.sa",
            // Crypto exchanges
            "coinbase.com", "kraken.com", "binance.com", "gemini.com", "crypto.com"
        ]
    )
}
