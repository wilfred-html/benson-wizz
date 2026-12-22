using Benson.Linux.Platform.Security;
using NUnit.Framework;

namespace Benson.Linux.Tests;

/// <summary>The one line shown when Privacy Shield is on but cannot fully mask secrets in this session.</summary>
[TestFixture]
public sealed class PrivacyMaskingStatusTests
{
    private const string Apt = "sudo apt install tesseract-ocr";

    [Test]
    public void NoLineWhenMaskingRunsFullyOrShieldIsOff()
    {
        Assert.That(PrivacyMaskingStatus.Describe(true, tesseractInstalled: true, isWayland: false, Apt), Is.Null);
        Assert.That(PrivacyMaskingStatus.Describe(false, tesseractInstalled: false, isWayland: true, Apt), Is.Null);
    }

    [TestCase(false, false, "tesseract")]
    [TestCase(true, true, "X11")]
    [TestCase(false, true, "tesseract")]
    public void EachCaseSaysWhatIsMissingAndTheFix(bool tesseract, bool wayland, string fix)
    {
        string? line = PrivacyMaskingStatus.Describe(true, tesseract, wayland, Apt);
        Assert.That(line, Is.Not.Null);
        Assert.That(line, Does.Contain(fix));
        if (!tesseract) Assert.That(line, Does.Contain(Apt));
        if (wayland) Assert.That(line, Does.Contain("Wayland"));
        Assert.That(line, Does.Not.Contain("\n"));
        Assert.That(line, Does.Not.Contain("\u2014"), "no em dashes in UI text");
    }

    [Test]
    public void LogsOncePerSession()
    {
        var status = new PrivacyMaskingStatus(() => false, isWayland: false, Apt);
        var log = new List<string>();
        status.LogOnce(privacyShieldEnabled: false, log.Add);
        Assert.That(log, Is.Empty, "nothing to say while Privacy Shield is off");
        for (int i = 0; i < 5; i++) status.LogOnce(privacyShieldEnabled: true, log.Add);
        Assert.That(log, Has.Count.EqualTo(1));
        Assert.That(log[0], Does.StartWith("Privacy Shield: "));
    }

    [Test]
    public void InstallCommandFollowsThePackageManager()
    {
        Assert.That(PrivacyMaskingStatus.TesseractInstallCommand(p => p == "/usr/bin/dnf"), Is.EqualTo("sudo dnf install tesseract"));
        Assert.That(PrivacyMaskingStatus.TesseractInstallCommand(p => p == "/usr/bin/pacman"), Does.StartWith("sudo pacman -S tesseract"));
        Assert.That(PrivacyMaskingStatus.TesseractInstallCommand(p => p == "/usr/bin/apt-get"), Is.EqualTo(Apt));
        Assert.That(PrivacyMaskingStatus.TesseractInstallCommand(_ => false), Is.EqualTo(Apt));
    }
}
