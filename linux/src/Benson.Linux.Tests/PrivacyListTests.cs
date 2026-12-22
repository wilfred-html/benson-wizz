using Benson.Core.Security;
using Benson.Linux.Platform.Apps;
using NUnit.Framework;

namespace Benson.Linux.Tests;

/// <summary>
/// The Privacy Shield list as the Linux app ships it: the shared file next to the app, every shared and
/// Linux entry in the list in use, and wallets named the way the policy matches them.
/// </summary>
[TestFixture]
public sealed class PrivacyListTests
{
    private static PrivacyAppList ShippedFile()
    {
        string path = Path.Combine(AppContext.BaseDirectory, "Resources", "Shared", PrivacyAppList.FileName);
        Assert.That(File.Exists(path), Is.True, "privacy-apps.json must ship next to the Linux app.");
        var decoded = PrivacyAppList.Decode(File.ReadAllBytes(path));
        Assert.That(decoded, Is.Not.Null);
        return decoded!;
    }

    [Test]
    public void ShippedFileMatchesTheBuiltInList()
    {
        var file = ShippedFile();
        Assert.That(file.SensitiveApps, Is.EqualTo(PrivacyAppList.BuiltIn.SensitiveApps));
        Assert.That(file.Platforms["linux"].SystemPrompts, Is.EqualTo(PrivacyAppList.BuiltIn.Platforms["linux"].SystemPrompts));
    }

    [Test]
    public void EffectiveListContainsEverySharedAndLinuxEntry()
    {
        var file = ShippedFile();
        var effective = new HashSet<string>(PrivacyAppPolicy.SensitiveProcessOrBundlePrefixes, StringComparer.Ordinal);
        foreach (var entry in file.SensitiveApps.Concat(file.Platforms["linux"].SensitiveApps))
            Assert.That(effective, Does.Contain(entry.ToLowerInvariant()), $"{entry} is missing on Linux.");
        foreach (var prompt in file.Platforms["linux"].SystemPrompts)
            Assert.That(PrivacyAppPolicy.IsSystemSecurityOrSelf(prompt), Is.True, $"{prompt} must stay hard-blocked on Linux.");
    }

    [TestCase("ledger-live-desktop", "ledger live", "Ledger Live", "Ledger Live")]
    [TestCase("trezor-suite", "trezor suite", "Trezor Suite", "Trezor Suite")]
    [TestCase("exodus", "exodus", "Exodus", "Exodus")]
    [TestCase("python3.12", "electrum", "Electrum", "Electrum")]
    [TestCase("bitcoin-qt", "bitcoin-qt", "Bitcoin-qt", "Bitcoin Core")]
    public void WalletsAreNamedAndHidden(string process, string instance, string cls, string expected)
    {
        string friendly = AppIdentity.FriendlyName(instance, cls, process, []);
        Assert.That(friendly, Is.EqualTo(expected));
        Assert.That(PrivacyAppPolicy.IsPrivacyBlocked(friendly, process, new HashSet<string>()), Is.True, $"{friendly} must be hidden.");
    }
}
