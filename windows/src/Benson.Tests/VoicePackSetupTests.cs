using Benson.Core.Models;
using Benson.Core.State;
using NUnit.Framework;

namespace Benson.Tests;

/// <summary>First-run setup never waits for the voice pack; these are the words it shows meanwhile.</summary>
[TestFixture]
public sealed class VoicePackSetupTests
{
    [Test]
    public void SetupFinishesWithoutWaitingForTheVoicePack()
    {
        Assert.That(VoicePackSetup.PrimaryButtonTitle, Is.EqualTo("Finish Setup"));

        string missing = VoicePackSetup.ModelDetail(false, false, null, "Parakeet v2", ParakeetModelChoice.EnglishV2.ApproxDownloadLabel());
        Assert.That(missing, Does.Contain("in the background"));
        Assert.That(missing, Does.Contain("Voice works right away"));

        Assert.That(
            VoicePackSetup.ModelDetail(false, true, "Downloading Parakeet v2 (~630 MB)\u2026", "Parakeet v2", "~630 MB"),
            Is.EqualTo("Downloading Parakeet v2 (~630 MB). You can finish setup now."));
        Assert.That(
            VoicePackSetup.ModelDetail(false, false, "Parakeet v2 download failed.", "Parakeet v2", "~630 MB"),
            Does.EndWith("Finish Setup tries again in the background."));
        Assert.That(VoicePackSetup.ModelDetail(true, false, null, "Parakeet v2", "~630 MB"), Does.StartWith("Parakeet v2 installed"));
    }

    [Test]
    public void DoneScreenSaysTheVoicePackIsStillOnItsWay()
    {
        Assert.That(VoicePackSetup.PendingNote(installed: true, downloading: false), Is.Null);
        Assert.That(VoicePackSetup.PendingNote(installed: false, downloading: true), Does.StartWith("The voice pack is downloading."));
        Assert.That(VoicePackSetup.PendingNote(installed: false, downloading: false), Does.StartWith("The voice pack will download in the background."));
        foreach (var text in new[] { VoicePackSetup.PendingNote(false, true)!, VoicePackSetup.DownloadStoppedReply })
            Assert.That(text, Does.Not.Contain("\u2014"), "no em dashes in UI text");
    }

    [Test]
    public void PendingFlagPersistsWithTheSettings()
    {
        var settings = new AppSettings();
        Assert.That(settings.VoicePackPendingFromSetup, Is.False, "a fresh install has nothing pending");
        settings.VoicePackPendingFromSetup = true;
        var json = System.Text.Json.JsonSerializer.Serialize(settings);
        var back = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(json);
        Assert.That(back?.VoicePackPendingFromSetup, Is.True);
    }
}
