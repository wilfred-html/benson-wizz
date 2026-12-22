using Benson.Core.Audio;
using Benson.Core.Models;
using Benson.Core.Security;
using NUnit.Framework;

namespace Benson.Tests;

/// <summary>
/// The Privacy Shield list shared with the macOS app (<c>resources/Shared/privacy-apps.json</c>): it loads,
/// matches the compiled-in copy, and every shared entry reaches the list the Windows and Linux core uses.
/// </summary>
[TestFixture]
public sealed class PrivacyAppListTests
{
    private static PrivacyAppList LoadSharedFile()
    {
        var path = VoiceLexicon.ResolveSharedFile(PrivacyAppList.FileName);
        Assert.That(path, Is.Not.Null, "resources/Shared/privacy-apps.json must be discoverable from the test runner.");
        var decoded = PrivacyAppList.Decode(File.ReadAllBytes(path!));
        Assert.That(decoded, Is.Not.Null, "privacy-apps.json must decode with every field present.");
        return decoded!;
    }

    [Test]
    public void SharedFile_MatchesBuiltInList_AndLoadsFromDisk()
    {
        var file = LoadSharedFile();
        var builtIn = PrivacyAppList.BuiltIn;
        Assert.That(file.SchemaVersion, Is.EqualTo(builtIn.SchemaVersion));
        Assert.That(file.Comment, Is.EqualTo(builtIn.Comment));
        Assert.That(file.SensitiveApps, Is.EqualTo(builtIn.SensitiveApps), "resources/Shared/privacy-apps.json and PrivacyAppList.BuiltIn drifted.");
        Assert.That(file.Platforms.Keys, Is.EquivalentTo(builtIn.Platforms.Keys));
        foreach (var (key, section) in builtIn.Platforms)
        {
            Assert.That(file.Platforms[key].SystemPrompts, Is.EqualTo(section.SystemPrompts), $"{key} system prompts drifted.");
            Assert.That(file.Platforms[key].SensitiveApps, Is.EqualTo(section.SensitiveApps), $"{key} sensitive apps drifted.");
        }
        Assert.That(file.SensitiveSites, Is.EqualTo(builtIn.SensitiveSites), "sensitiveSites in privacy-apps.json and PrivacyAppList.BuiltIn drifted.");
        Assert.That(builtIn.SensitiveSites, Has.Length.EqualTo(106));
        Assert.That(PrivacyAppList.LoadFromDisk(), Is.Not.Null, "LoadFromDisk must find and decode the shared file.");
    }

    [Test]
    public void WindowsCopy_IsByteIdenticalToTheMacFile()
    {
        // windows/resources/Shared/privacy-apps.json must stay a byte-for-byte copy of Resources/Shared/privacy-apps.json.
        string? root = null;
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            if (File.Exists(Path.Combine(dir.FullName, "Resources", "Shared", PrivacyAppList.FileName)) &&
                File.Exists(Path.Combine(dir.FullName, "windows", "resources", "Shared", PrivacyAppList.FileName)))
            {
                root = dir.FullName;
                break;
            }
        }
        Assume.That(root, Is.Not.Null, "the macOS copy is not part of this checkout");
        var mac = File.ReadAllBytes(Path.Combine(root!, "Resources", "Shared", PrivacyAppList.FileName));
        var windows = File.ReadAllBytes(Path.Combine(root!, "windows", "resources", "Shared", PrivacyAppList.FileName));
        Assert.That(windows, Is.EqualTo(mac));
    }

    [Test]
    public void ResolvedSites_AreBuiltInPlusFileAdditions_LowercaseWithoutRepeats_AndNeverShortened()
    {
        var builtIn = PrivacyAppList.BuiltIn;
        Assert.That(PrivacyAppList.Active.SensitiveSites, Is.SupersetOf(builtIn.SensitiveSites));
        Assert.That(PrivacyAppList.Active.SensitiveSites, Is.Unique);
        Assert.That(SensitiveSites.BuiltIn, Does.Contain("chase.com"));

        var extra = builtIn with { SensitiveSites = ["WWW.Example-Bank.com.", "chase.com", "not a host", "", "Example-Bank.com"] };
        var merged = PrivacyAppList.Resolve([builtIn, extra], PrivacyAppList.CorePlatformKeys);
        Assert.That(merged.SensitiveSites, Does.Contain("example-bank.com"));
        Assert.That(merged.SensitiveSites, Is.Unique);
        Assert.That(merged.SensitiveSites.Take(builtIn.SensitiveSites.Length), Is.EqualTo(builtIn.SensitiveSites), "built-in first, in file order");
        Assert.That(merged.SensitiveSites, Does.Not.Contain("not a host"));
        Assert.That(merged.SensitiveSites.All(h => h == h.ToLowerInvariant()), Is.True);

        // A file with fewer sites (or none) never shortens the list.
        var fewer = builtIn with { SensitiveSites = ["chase.com"] };
        Assert.That(PrivacyAppList.Resolve([builtIn, fewer], PrivacyAppList.CorePlatformKeys).SensitiveSites, Is.EqualTo(builtIn.SensitiveSites));
    }

    [Test]
    public void FileWithoutSites_StillLoads()
    {
        var json = System.Text.Encoding.UTF8.GetString(PrivacyAppList.EncodeUtf8(PrivacyAppList.BuiltIn));
        using var doc = System.Text.Json.JsonDocument.Parse(json);
        var withoutSites = new System.Text.Json.Nodes.JsonObject();
        foreach (var prop in doc.RootElement.EnumerateObject())
        {
            if (prop.Name == "sensitiveSites") continue;
            withoutSites[prop.Name] = System.Text.Json.Nodes.JsonNode.Parse(prop.Value.GetRawText());
        }
        var decoded = PrivacyAppList.Decode(withoutSites.ToJsonString());
        Assert.That(decoded, Is.Not.Null, "a file written before sites existed must still load");
        Assert.That(decoded!.SensitiveSites, Is.Empty);
        Assert.That(PrivacyAppList.Resolve([PrivacyAppList.BuiltIn, decoded], PrivacyAppList.CorePlatformKeys).SensitiveSites, Has.Count.EqualTo(106));
    }

    [TestCase("chase.com", "chase.com", true)]
    [TestCase("online.chase.com", "chase.com", true)]
    [TestCase("secure.online.chase.com", "chase.com", true)]
    [TestCase("www.chase.com", "chase.com", true)]
    [TestCase("CHASE.COM.", "chase.com", true)]
    [TestCase("notchase.com", "chase.com", false)]
    [TestCase("chase.com.evil.net", "chase.com", false)]
    [TestCase("chase.co", "chase.com", false)]
    [TestCase("pass.proton.me", "pass.proton.me", true)]
    [TestCase("mail.proton.me", "pass.proton.me", false)]
    [TestCase("", "chase.com", false)]
    public void HostMatchesSite_OnlyItselfAndItsSubdomains(string host, string site, bool expected)
    {
        Assert.That(SensitiveSites.HostIsOn(host, site), Is.EqualTo(expected));
    }

    [TestCase("WWW.Chase.COM.", "chase.com")]
    [TestCase("  online.chase.com  ", "online.chase.com")]
    [TestCase("*.chase.com", "chase.com")]
    [TestCase("www.com", "www.com")]
    [TestCase("localhost", null)]
    [TestCase("chase..com", null)]
    [TestCase("-chase.com", null)]
    [TestCase("chase com", null)]
    [TestCase("", null)]
    public void NormalizedHost_LowercasesAndStripsTrailingDotAndWww(string raw, string? expected)
    {
        Assert.That(SensitiveSites.NormalizedHost(raw), Is.EqualTo(expected));
    }

    [TestCase("mybank.com", "mybank.com")]
    [TestCase("https://online.mybank.com/login", "online.mybank.com")]
    [TestCase("https://www.mybank.com/login?x=1", "mybank.com")]
    [TestCase("http://MyBank.co.uk", "mybank.co.uk")]
    [TestCase("mybank.com/login", "mybank.com")]
    [TestCase("mybank.com:443", "mybank.com")]
    [TestCase("cash.app", "cash.app")]
    [TestCase("app.nordpass.com", "app.nordpass.com")]
    [TestCase("1Password", null)]
    [TestCase("Keychain Access", null)]
    [TestCase("Windows Security", null)]
    [TestCase("notepad.exe", null)]
    [TestCase("1Password.exe", null)]
    [TestCase("com.agilebits.onepassword", null)]
    [TestCase("org.keepassxc.KeePassXC", null)]
    [TestCase("me.proton.pass", null)]
    [TestCase("python3.12", null)]
    [TestCase("ftp://files.mybank.com", null)]
    [TestCase("", null)]
    public void HiddenListEntry_IsASiteOnlyWhenItLooksLikeOne(string entry, string? expected)
    {
        Assert.That(SensitiveSites.SiteHostFromEntry(entry), Is.EqualTo(expected));
        Assert.That(SensitiveSites.StoredEntry(entry), Is.EqualTo(expected ?? entry.Trim()));
    }

    [TestCase("https://secure.chase.com/web/auth/dashboard", "secure.chase.com")]
    [TestCase("online.chase.com/login", "online.chase.com")]
    [TestCase("chase.com", "chase.com")]
    [TestCase("chrome://newtab", null)]
    [TestCase("about:blank", null)]
    [TestCase("edge://settings", null)]
    [TestCase("file:///C:/Users/me/report.html", null)]
    [TestCase("how do I log in to chase", null)]
    [TestCase("", null)]
    public void AddressBarText_GivesTheWebHost(string address, string? expected)
    {
        Assert.That(SensitiveSites.HostOfAddress(address), Is.EqualTo(expected));
    }

    [Test]
    public void Match_UserSitesWinOverTheBuiltInList()
    {
        string[] user = ["mybank.com", "chase.com"];
        Assert.That(SensitiveSites.Match("online.mybank.com", user), Is.EqualTo(SensitiveSiteMatch.HiddenByUser));
        Assert.That(SensitiveSites.Match("secure.chase.com", user), Is.EqualTo(SensitiveSiteMatch.HiddenByUser));
        Assert.That(SensitiveSites.Match("www.paypal.com", user), Is.EqualTo(SensitiveSiteMatch.BuiltIn));
        Assert.That(SensitiveSites.Match("youtube.com", user), Is.Null);
        Assert.That(SensitiveSites.Match("youtube.com", []), Is.Null);
        Assert.That(SensitiveSites.Refusal(SensitiveSiteMatch.BuiltIn), Is.EqualTo("Benson doesn't work on bank or password manager sites."));
        Assert.That(SensitiveSites.Refusal(SensitiveSiteMatch.HiddenByUser), Is.EqualTo("Benson doesn't work on sites you hide in Privacy & Safety."));
        Assert.That(SensitiveSites.UserSites(["1Password", "https://www.mybank.com/x", "MYBANK.com", "notes.app.example.org"]),
            Is.EqualTo(new[] { "mybank.com", "notes.app.example.org" }));
    }

    [Test]
    public void Guard_HidesABrowserOnASensitiveSite_UntilItLeaves()
    {
        var guard = new SensitiveSiteGuard();
        var chrome = new RunningAppInfo(4242, "Google Chrome", "chrome");
        var events = new List<(string App, bool Hidden)>();
        guard.HiddenChanged += (b, hidden) => events.Add((b.AppName, hidden));
        guard.UpdateUserEntries(["1Password", "mybank.com"]);

        Assert.That(guard.Report(chrome, new BrowserTabAddress("https://online.chase.com/dashboard", true)), Is.True);
        Assert.That(guard.IsHiding("Google Chrome", "chrome.exe"), Is.True);
        Assert.That(guard.IsHiding("Online banking - Google Chrome", "chrome"), Is.True, "every window of that browser");
        Assert.That(guard.IsHiding("Firefox", "firefox"), Is.False);
        Assert.That(guard.HiddenMatch(4242), Is.EqualTo(SensitiveSiteMatch.BuiltIn));

        // An address that could not be read leaves it hidden; a known safe page shows it again.
        Assert.That(guard.Report(chrome, BrowserTabAddress.Unknown), Is.False);
        Assert.That(guard.IsHiding("Google Chrome", "chrome"), Is.True);
        Assert.That(guard.Report(chrome, new BrowserTabAddress("chrome://newtab", true)), Is.True);
        Assert.That(guard.IsHiding("Google Chrome", "chrome"), Is.False);

        // A site the user hides, shown in the address bar's short form.
        guard.Report(chrome, new BrowserTabAddress("app.mybank.com/accounts", true));
        Assert.That(guard.HiddenMatch(4242), Is.EqualTo(SensitiveSiteMatch.HiddenByUser));
        guard.Forget(4242);
        Assert.That(guard.HiddenBrowsers, Is.Empty);
        Assert.That(events, Is.EqualTo(new[] { ("Google Chrome", true), ("Google Chrome", false), ("Google Chrome", true), ("Google Chrome", false) }));
    }

    [Test]
    public void Guard_RefusesCommandsWhileTheFrontBrowserShowsAHiddenSite()
    {
        var guard = new SensitiveSiteGuard();
        string address = "https://www.paypal.com/myaccount";
        var front = new RunningAppInfo(5151, "Microsoft Edge", "msedge");
        int reads = 0;
        guard.Configure(() => front, _ => { reads++; return new BrowserTabAddress(address, true); });
        Assert.That(guard.RefusalForFrontmostApp(), Is.EqualTo(SensitiveSites.BuiltInRefusal));
        Assert.That(reads, Is.EqualTo(1));
        Assert.That(guard.RefusalForFrontmostApp(maxAgeMs: 60_000), Is.EqualTo(SensitiveSites.BuiltInRefusal));
        Assert.That(reads, Is.EqualTo(1), "a recent check is reused");

        address = "https://www.youtube.com/";
        Assert.That(guard.RefusalForFrontmostApp(maxAgeMs: 0), Is.Null);

        front = new RunningAppInfo(77, "Notepad", "notepad");
        Assert.That(guard.RefusalForFrontmostApp(), Is.Null, "only browsers are checked");
    }

    [Test]
    public void PrivacyPolicy_TreatsAHiddenBrowserLikeAHiddenApp()
    {
        var none = new HashSet<string>();
        var brave = new RunningAppInfo(9898, "Brave Browser", "brave");
        try
        {
            Assert.That(PrivacyAppPolicy.IsPrivacyBlocked("Brave Browser", "brave.exe", none), Is.False);
            SensitiveSiteGuard.Shared.Report(brave, new BrowserTabAddress("https://vault.bitwarden.com/#/vault", true));
            Assert.That(PrivacyAppPolicy.IsPrivacyBlocked("Brave Browser", "brave.exe", none), Is.True);
            var risk = SafetyGate.EvaluateRisk(new ActionStep { Op = "click", X = 10, Y = 10 }, targetAppName: "Brave Browser", targetProcessOrBundle: "brave");
            Assert.That(risk?.HardBlocked, Is.True, "no clicks in a browser showing a sensitive site");
        }
        finally
        {
            SensitiveSiteGuard.Shared.Forget(brave.Pid);
        }
        Assert.That(PrivacyAppPolicy.IsPrivacyBlocked("Brave Browser", "brave.exe", none), Is.False);
    }

    [Test]
    public void EffectiveList_ContainsEverySharedEntry()
    {
        var file = LoadSharedFile();
        var effective = new HashSet<string>(PrivacyAppPolicy.SensitiveProcessOrBundlePrefixes, StringComparer.Ordinal);
        var none = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var expected = file.SensitiveApps
            .Concat(PrivacyAppList.CorePlatformKeys.SelectMany(k => file.Platforms[k].SensitiveApps));
        foreach (var entry in expected)
        {
            Assert.That(effective.Contains(entry.ToLowerInvariant()), Is.True, $"{entry} is missing from the Privacy Shield list.");
            Assert.That(PrivacyAppPolicy.IsPrivacyBlocked(entry, entry, none), Is.True, $"{entry} is not blocked.");
        }
        foreach (var prompt in PrivacyAppList.CorePlatformKeys.SelectMany(k => file.Platforms[k].SystemPrompts))
        {
            Assert.That(PrivacyAppPolicy.IsSystemSecurityOrSelf(prompt), Is.True, $"{prompt} must stay hard-blocked.");
        }
    }

    [Test]
    public void BrokenFile_NeverShortensTheList()
    {
        Assert.That(PrivacyAppList.Decode("not json"), Is.Null);
        Assert.That(PrivacyAppList.Decode("{}"), Is.Null, "Missing fields must be rejected, not defaulted.");
        var shortList = PrivacyAppList.BuiltIn with { SensitiveApps = ["1password"] };
        Assert.That(PrivacyAppList.Decode(PrivacyAppList.EncodeUtf8(shortList)), Is.Null);
        var future = PrivacyAppList.BuiltIn with { SchemaVersion = 99 };
        Assert.That(PrivacyAppList.Decode(PrivacyAppList.EncodeUtf8(future)), Is.Null);

        var extra = PrivacyAppList.BuiltIn with { SensitiveApps = [.. PrivacyAppList.BuiltIn.SensitiveApps, "Example Vault"] };
        var merged = PrivacyAppList.Resolve([PrivacyAppList.BuiltIn, extra], PrivacyAppList.CorePlatformKeys);
        Assert.That(merged.SensitiveApps, Does.Contain("example vault"));
        Assert.That(merged.SensitiveApps, Is.Unique);
        Assert.That(merged.SensitiveApps, Is.SupersetOf(PrivacyAppList.BuiltIn.SensitiveApps));
    }

    [TestCase("Ledger Live", "Ledger Live.exe")]
    [TestCase("Ledger Live", "ledger-live-desktop")]
    [TestCase("Trezor Suite", "Trezor Suite.exe")]
    [TestCase("Trezor Suite", "trezor-suite")]
    [TestCase("Exodus", "Exodus.exe")]
    [TestCase("Electrum", "electrum-4.5.8.exe")]
    [TestCase("Bitcoin Core", "bitcoin-qt.exe")]
    [TestCase("Sparrow Wallet", "Sparrow.exe")]
    public void CryptoWallets_AreHidden(string appName, string process)
    {
        var excluded = PrivacyAppPolicy.ParseExcludedAppNames(AppSettings.DefaultExcludedApps);
        Assert.That(PrivacyAppPolicy.IsPrivacyBlocked(appName, process, excluded), Is.True);
        Assert.That(PrivacyAppPolicy.IsPrivacyBlocked(appName, process, new HashSet<string>()), Is.True);
        var risk = SafetyGate.EvaluateRisk(new ActionStep { Op = "click", X = 10, Y = 10 }, targetAppName: appName, targetProcessOrBundle: process);
        Assert.That(risk?.HardBlocked, Is.True, $"clicking in {appName} must be hard-blocked");
    }

    [Test]
    public void OrdinaryApps_StayVisible()
    {
        var none = new HashSet<string>();
        Assert.That(PrivacyAppPolicy.IsPrivacyBlocked("Notepad", "notepad.exe", none), Is.False);
        Assert.That(PrivacyAppPolicy.IsPrivacyBlocked("Google Chrome", "chrome.exe", none), Is.False);
        Assert.That(PrivacyAppPolicy.IsPrivacyBlocked("Files", "nautilus", none), Is.False);
        Assert.That(PrivacyAppPolicy.IsSystemSecurityOrSelf("explorer.exe"), Is.False);
    }
}
