using System.Text.Json;
using System.Text.Json.Serialization;
using Benson.Core.Audio;

namespace Benson.Core.Security;

/// <summary>
/// The apps Privacy Shield hides (password managers, authenticators, private messengers and mail,
/// keyrings, crypto wallets), the sites it hides (bank, payment and password manager sites, see
/// <see cref="SensitiveSites"/>) and the system security prompts Benson never reads or drives.
///
/// The source of truth is <c>resources/Shared/privacy-apps.json</c>, a byte-for-byte copy of the macOS
/// app's <c>Resources/Shared/privacy-apps.json</c>, so the three apps stop drifting. <see cref="BuiltIn"/>
/// is the same data compiled in; a test asserts the two are identical. The list in use is the built-in one
/// plus anything the file adds, so a missing or broken file can never shorten it. This core serves both the
/// Windows and the Linux app, so it applies both platform sections, as it always has.
/// </summary>
public sealed record PrivacyAppList
{
    public const string FileName = "privacy-apps.json";
    public const int CurrentSchemaVersion = 1;

    /// <summary>The platform sections the shared core applies.</summary>
    public static readonly string[] CorePlatformKeys = ["windows", "linux"];

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = false,
        ReadCommentHandling = JsonCommentHandling.Disallow,
        AllowTrailingCommas = false,
        WriteIndented = true
    };

    public sealed record PlatformSection
    {
        /// <summary>System security prompts and processes never read or driven, even with Privacy Shield off (exact names).</summary>
        [JsonPropertyName("systemPrompts")]
        public required string[] SystemPrompts { get; init; }

        /// <summary>Additions to the shared Privacy Shield list that only make sense on this platform.</summary>
        [JsonPropertyName("sensitiveApps")]
        public required string[] SensitiveApps { get; init; }
    }

    [JsonPropertyName("schemaVersion")]
    public required int SchemaVersion { get; init; }

    [JsonPropertyName("comment")]
    public required string Comment { get; init; }

    /// <summary>Shared by every platform: lowercase app names, process names and bundle IDs, matched exactly or as a prefix followed by '.', '-' or a space.</summary>
    [JsonPropertyName("sensitiveApps")]
    public required string[] SensitiveApps { get; init; }

    /// <summary>Keyed by "mac", "windows" and "linux".</summary>
    [JsonPropertyName("platforms")]
    public required Dictionary<string, PlatformSection> Platforms { get; init; }

    /// <summary>
    /// Shared by every platform: lowercase hostnames of password manager vaults, banks, payment services and crypto
    /// exchanges. A site matches that host and its subdomains, and a browser tab showing one is treated like a
    /// hidden app. A file written before sites existed still loads, with none of its own.
    /// </summary>
    [JsonPropertyName("sensitiveSites")]
    public string[] SensitiveSites { get; init; } = [];

    /// <summary>A file that drops most of the list or a platform's prompts is treated as broken.</summary>
    [JsonIgnore]
    public bool IsUsable =>
        SensitiveApps is { Length: >= 20 } &&
        Platforms is not null &&
        CorePlatformKeys.All(k => Platforms.TryGetValue(k, out var s) && s?.SystemPrompts is { Length: > 0 } && s.SensitiveApps is not null);

    public static PrivacyAppList? Decode(ReadOnlySpan<byte> utf8Json)
    {
        try
        {
            var list = JsonSerializer.Deserialize<PrivacyAppList>(utf8Json, JsonOptions);
            if (list is null || list.SchemaVersion != CurrentSchemaVersion || !list.IsUsable) return null;
            return list;
        }
        catch
        {
            return null;
        }
    }

    public static PrivacyAppList? Decode(string json) =>
        string.IsNullOrWhiteSpace(json) ? null : Decode(System.Text.Encoding.UTF8.GetBytes(json));

    public static byte[] EncodeUtf8(PrivacyAppList list) => JsonSerializer.SerializeToUtf8Bytes(list, JsonOptions);

    public static PrivacyAppList? LoadFromDisk()
    {
        foreach (var dir in VoiceLexicon.SharedResourceDirectories())
        {
            var path = Path.Combine(dir, FileName);
            try
            {
                if (!File.Exists(path)) continue;
                var decoded = Decode(File.ReadAllBytes(path));
                if (decoded is not null) return decoded;
            }
            catch
            {
                // Try the next candidate directory.
            }
        }
        return null;
    }

    /// <summary>
    /// The lists one app uses: the shared entries plus the given platform sections, and the sensitive site hosts
    /// (normalized, in file order, without repeats).
    /// </summary>
    public sealed record Resolved(IReadOnlyList<string> SensitiveApps, IReadOnlyList<string> SystemPrompts, IReadOnlyList<string> SensitiveSites);

    public static Resolved Resolve(IEnumerable<PrivacyAppList> lists, IReadOnlyList<string> platformKeys)
    {
        var seenSensitive = new HashSet<string>(StringComparer.Ordinal);
        var sensitive = new List<string>(128);
        var seenPrompts = new HashSet<string>(StringComparer.Ordinal);
        var prompts = new List<string>(48);
        var seenSites = new HashSet<string>(StringComparer.Ordinal);
        var sites = new List<string>(128);

        static string Norm(string? raw) => (raw ?? string.Empty).Trim().ToLowerInvariant();
        void AddSensitive(string? raw)
        {
            var token = Norm(raw);
            if (token.Length > 0 && seenSensitive.Add(token)) sensitive.Add(token);
        }

        foreach (var list in lists)
        {
            foreach (var entry in list.SensitiveApps) AddSensitive(entry);
            foreach (var raw in list.SensitiveSites ?? [])
            {
                if (global::Benson.Core.Security.SensitiveSites.NormalizedHost(raw) is { } host && seenSites.Add(host)) sites.Add(host);
            }
            foreach (var key in platformKeys)
            {
                if (!list.Platforms.TryGetValue(key, out var section) || section is null) continue;
                foreach (var entry in section.SensitiveApps) AddSensitive(entry);
                foreach (var raw in section.SystemPrompts)
                {
                    var token = Norm(raw);
                    if (token.Length > 0 && seenPrompts.Add(token)) prompts.Add(token);
                }
            }
        }
        return new Resolved(sensitive, prompts, sites);
    }

    // MARK: - Built-in data (must equal resources/Shared/privacy-apps.json)

    public static PrivacyAppList BuiltIn { get; } = new()
    {
        SchemaVersion = 1,
        Comment = "Apps and sites Privacy Shield hides from screenshots, the accessibility tree, OCR and Benson's hands on every platform, and the system security prompts each platform never reads or drives (even with Privacy Shield off). App entries are lowercase; an entry matches an app name, process name or bundle ID exactly, or as a prefix followed by '.', '-' or a space. Site entries (sensitiveSites) are lowercase hostnames of bank, payment and password manager sites; one matches that host and its subdomains, and a browser tab showing one is treated like a hidden app. Loaded by the macOS app (Resources/Shared) and the shared Windows and Linux core (windows/resources/Shared, kept identical by a test). Each app also compiles in the same list, so a missing or broken file never shortens it.",
        SensitiveApps =
        [
            "com.apple.securityagent", "com.apple.localauthentication.uiagent", "com.apple.coreservicesuiagent",
            "com.apple.passwords", "com.apple.keychainaccess", "passwords", "keychain access", "1password",
            "1password7", "1password8", "onepassword", "com.1password", "com.agilebits.onepassword",
            "com.agilebits.onepassword4", "com.agilebits.onepassword7", "bitwarden", "com.bitwarden", "keepass",
            "keepass2", "keepassxc", "org.keepassxc", "dashlane", "com.dashlane", "lastpass", "com.lastpass",
            "protonpass", "proton pass", "me.proton.pass", "ch.protonmail.pass", "protonmail", "proton mail",
            "ch.protonmail", "me.proton.mail", "tutanota", "tuta", "de.tutao.tutanota", "enpass", "in.sinew.enpass",
            "roboform", "com.siber.roboform", "nordpass", "com.nordpass", "keeper", "keeperpasswordmanager",
            "com.callpod.keeper", "icloudpasswords", "icloud passwords", "authy", "com.authy", "com.twilio.authy",
            "ente_auth", "ente auth", "io.ente.auth", "yubico authenticator", "com.yubico.yubioath", "pwsafe",
            "passwordsafe", "strongbox", "com.strongboxsafe", "macpass", "com.hicknhacksoftware.macpass", "secrets",
            "com.outercorner.secrets", "signal", "org.whispersystems.signal-desktop", "ledger live",
            "com.ledger.live", "trezor suite", "io.trezor.trezorsuite", "exodus", "com.exodus", "phantom",
            "app.phantom", "electrum", "org.electrum", "keeper password manager", "seahorse", "org.gnome.seahorse",
            "kwalletmanager", "kwalletmanager5", "org.kde.kwalletmanager", "com.bitwarden.desktop", "ledger-live",
            "trezor-suite", "bitcoin core", "bitcoin-qt", "org.bitcoincore.bitcoin-qt",
            "org.bitcoinfoundation.bitcoin-qt", "sparrow wallet", "com.sparrowwallet.sparrow", "wasabi wallet",
            "wassabee", "atomic wallet", "monero-wallet-gui"
        ],
        Platforms = new Dictionary<string, PlatformSection>(StringComparer.Ordinal)
        {
            ["mac"] = new()
            {
                SystemPrompts =
                [
                    "com.apple.securityagent", "com.apple.localauthentication.uiagent",
                    "com.apple.coreservicesuiagent", "com.apple.keychainaccess"
                ],
                SensitiveApps = []
            },
            ["windows"] = new()
            {
                SystemPrompts =
                [
                    "consent", "credentialuibroker", "lockapp", "logonui", "winlogon", "sechealthui",
                    "securityhealthsystray", "securityhealthservice", "smartscreen", "pickerhost",
                    "windows security", "useraccountcontrolsettings", "bioenrollmenthost", "lsass", "lsaiso",
                    "regedit", "taskmgr", "mmc"
                ],
                SensitiveApps =
                [
                    "consent", "credentialuibroker", "lockapp", "logonui", "winlogon", "sechealthui", "smartscreen",
                    "securityhealthsystray"
                ]
            },
            ["linux"] = new()
            {
                SystemPrompts =
                [
                    "gcr-prompter", "gcr4-ssh-askpass", "polkit-gnome-authentication-agent-1",
                    "polkit-kde-authentication-agent-1", "polkit-mate-authentication-agent-1", "lxpolkit",
                    "xfce-polkit", "pinentry", "pinentry-gnome3", "pinentry-gtk-2", "pinentry-qt", "ksshaskpass",
                    "ssh-askpass"
                ],
                SensitiveApps = []
            }
        },
        SensitiveSites =
        [
            // Password manager web vaults
            "1password.com", "1password.ca", "1password.eu", "bitwarden.com", "bitwarden.eu", "lastpass.com",
            "dashlane.com", "keepersecurity.com", "keepersecurity.eu", "nordpass.com", "pass.proton.me", "roboform.com",
            "passwords.google.com", "vault.zoho.com",
            // Banks, cards and payments
            "chase.com", "bankofamerica.com", "wellsfargo.com", "citi.com", "citibank.com", "capitalone.com",
            "usbank.com", "pnc.com", "schwab.com", "fidelity.com", "vanguard.com", "americanexpress.com",
            "discover.com", "ally.com", "sofi.com", "chime.com", "usaa.com", "navyfederal.org", "truist.com",
            "tdbank.com", "citizensbank.com", "regions.com", "key.com", "53.com", "huntington.com", "synchrony.com",
            "mysynchrony.com", "marcus.com", "etrade.com", "robinhood.com", "merrilledge.com", "ml.com",
            "betterment.com", "wealthfront.com", "paypal.com", "venmo.com", "cash.app", "wise.com", "revolut.com",
            "monzo.com", "barclays.co.uk", "hsbc.com", "hsbc.co.uk", "lloydsbank.com", "lloydsbank.co.uk",
            "natwest.com", "santander.co.uk", "nationwide.co.uk", "halifax.co.uk", "halifax-online.co.uk", "tsb.co.uk",
            "starlingbank.com", "firstdirect.com", "virginmoney.com", "rbs.co.uk", "bankofscotland.co.uk", "n26.com",
            "bunq.com", "deutsche-bank.de", "commerzbank.de", "sparkasse.de", "ing.nl", "ing.de", "abnamro.nl",
            "rabobank.nl", "rbcroyalbank.com", "td.com", "scotiabank.com", "bmo.com", "cibc.com", "tangerine.ca",
            "desjardins.com", "commbank.com.au", "westpac.com.au", "anz.com", "anz.com.au", "nab.com.au",
            "onlinesbi.sbi", "hdfcbank.com", "icicibank.com", "axisbank.com", "mufg.jp", "smbc.co.jp",
            "mizuhobank.co.jp", "jp-bank.japanpost.jp", "emiratesnbd.com", "alrajhibank.com.sa",
            // Crypto exchanges
            "coinbase.com", "kraken.com", "binance.com", "gemini.com", "crypto.com"
        ]
    };

    // Declared after BuiltIn so the static initializers run in order.
    private static readonly Lazy<Resolved> ActiveLazy = new(() =>
    {
        var lists = new List<PrivacyAppList> { BuiltIn };
        if (LoadFromDisk() is { } file) lists.Add(file);
        return Resolve(lists, CorePlatformKeys);
    }, LazyThreadSafetyMode.ExecutionAndPublication);

    /// <summary>The lists in use: built-in first, then anything the shared file adds.</summary>
    public static Resolved Active => ActiveLazy.Value;
}
