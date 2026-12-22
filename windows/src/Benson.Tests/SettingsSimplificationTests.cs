using System.Text.Json;
using Benson.Core.Audio;
using Benson.Core.Brain;
using Benson.Core.Models;
using Benson.Core.Security;
using Benson.Core.State;
using NUnit.Framework;

namespace Benson.Tests;

/// <summary>
/// Settings that became automatic or were removed: old saved values load cleanly and can never switch an automatic
/// behaviour back, and effort has exactly three levels.
/// </summary>
[TestFixture]
public sealed class SettingsSimplificationTests
{
    private string _dir = string.Empty;

    [SetUp]
    public void SetUp()
    {
        _dir = Path.Combine(Path.GetTempPath(), $"benson-settings-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_dir);
    }

    [TearDown]
    public void TearDown()
    {
        try { Directory.Delete(_dir, recursive: true); } catch { }
    }

    private string WriteSettings(string json)
    {
        var path = Path.Combine(_dir, $"settings-{Guid.NewGuid():N}.json");
        File.WriteAllText(path, json);
        return path;
    }

    private AppState StateFrom(string settingsPath, bool earlybird = true) =>
        new(new InMemorySecretStore(), earlybirdAvailable: earlybird, settingsPath: settingsPath, eventsLogPath: Path.Combine(_dir, "events.log"));

    [TestCase("Lowest", ReasoningEffortLevel.Lowest)]
    [TestCase("Low", ReasoningEffortLevel.Lowest)]
    [TestCase("low", ReasoningEffortLevel.Lowest)]
    [TestCase("Medium", ReasoningEffortLevel.Medium)]
    [TestCase("High", ReasoningEffortLevel.High)]
    [TestCase("Max", ReasoningEffortLevel.High)]
    [TestCase("max", ReasoningEffortLevel.High)]
    [TestCase("Ultra", ReasoningEffortLevel.Lowest)]
    [TestCase("", ReasoningEffortLevel.Lowest)]
    public void SavedEffort_FoldsIntoFastBalancedOrThorough(string saved, ReasoningEffortLevel expected)
    {
        var path = WriteSettings($$"""{ "ReasoningEffort": "{{saved}}", "WakeWord": "hey benson" }""");
        var loaded = SettingsStore.Load(path);
        Assert.That(loaded.WakeWord, Is.EqualTo("hey benson"), "the rest of the file still loads");
        Assert.That(loaded.ReasoningEffort, Is.EqualTo(expected));
        Assert.That(StateFrom(path).ReasoningEffort, Is.EqualTo(expected));
    }

    [TestCase(0, ReasoningEffortLevel.Lowest)]
    [TestCase(1, ReasoningEffortLevel.Lowest)]
    [TestCase(2, ReasoningEffortLevel.Medium)]
    [TestCase(3, ReasoningEffortLevel.High)]
    [TestCase(4, ReasoningEffortLevel.High)]
    [TestCase(42, ReasoningEffortLevel.Lowest)]
    public void SavedEffortAsNumber_AlsoFolds(int saved, ReasoningEffortLevel expected)
    {
        var path = WriteSettings($$"""{ "ReasoningEffort": {{saved}} }""");
        Assert.That(SettingsStore.Load(path).ReasoningEffort, Is.EqualTo(expected));
    }

    [Test]
    public void Effort_HasThreeLevels_AndEverySetFolds()
    {
        Assert.That(CoreEnumExtensions.SettingLevels, Is.EqualTo(new[] { ReasoningEffortLevel.Lowest, ReasoningEffortLevel.Medium, ReasoningEffortLevel.High }));
        Assert.That(CoreEnumExtensions.SettingLevels.Select(l => l.DisplayName()), Is.EqualTo(new[] { "Fast", "Balanced", "Thorough" }));
        Assert.That(ReasoningEffortLevel.Low.Folded(), Is.EqualTo(ReasoningEffortLevel.Lowest));
        Assert.That(ReasoningEffortLevel.Max.Folded(), Is.EqualTo(ReasoningEffortLevel.High));
        Assert.That(ReasoningEffortLevel.Max.DisplayName(), Is.EqualTo("Thorough"));

        Assert.That(ReasoningEffortLevel.Lowest.Stepped(1), Is.EqualTo(ReasoningEffortLevel.Medium));
        Assert.That(ReasoningEffortLevel.Medium.Stepped(1), Is.EqualTo(ReasoningEffortLevel.High));
        Assert.That(ReasoningEffortLevel.High.Stepped(1), Is.EqualTo(ReasoningEffortLevel.High));
        Assert.That(ReasoningEffortLevel.High.Stepped(-1), Is.EqualTo(ReasoningEffortLevel.Medium));
        Assert.That(ReasoningEffortLevel.Lowest.Stepped(-1), Is.EqualTo(ReasoningEffortLevel.Lowest));
        Assert.That(ReasoningEffortLevel.Low.Stepped(1), Is.EqualTo(ReasoningEffortLevel.Medium));

        var path = Path.Combine(_dir, "effort.json");
        var state = StateFrom(path);
        state.ReasoningEffort = ReasoningEffortLevel.Max; // a spoken "max effort"
        Assert.That(state.ReasoningEffort, Is.EqualTo(ReasoningEffortLevel.High));
        state.ReasoningEffort = ReasoningEffortLevel.Low;
        Assert.That(state.ReasoningEffort, Is.EqualTo(ReasoningEffortLevel.Lowest));
        state.ReasoningEffort = ReasoningEffortLevel.High;
        Assert.That(File.ReadAllText(path), Does.Contain("\"ReasoningEffort\": \"High\""));
    }

    [Test]
    public void DeepEscalation_IsPartOfThorough_AndAutoBumpIsAlwaysOn()
    {
        var state = StateFrom(Path.Combine(_dir, "deep.json"));
        var changed = new List<string>();
        state.PropertyChanged += (_, e) => changed.Add(e.PropertyName ?? string.Empty);

        state.ReasoningEffort = ReasoningEffortLevel.Lowest;
        Assert.That(state.UseDeepEscalation, Is.False, "Fast never escalates");
        state.ReasoningEffort = ReasoningEffortLevel.Medium;
        Assert.That(state.UseDeepEscalation, Is.False, "Balanced never escalates");
        state.ReasoningEffort = ReasoningEffortLevel.High;
        Assert.That(state.UseDeepEscalation, Is.True, "Thorough escalates");
        Assert.That(changed, Does.Contain(nameof(AppState.UseDeepEscalation)));

        var thorough = new AppSettings { ReasoningEffort = ReasoningEffortLevel.High };
        Assert.That(AgentCoreSettings.UseDeepEscalation(thorough), Is.True);
        Assert.That(AgentCoreSettings.UseDeepEscalation(new AppSettings { ReasoningEffort = ReasoningEffortLevel.Medium }), Is.False);

        // A stuck step still thinks harder for a turn, at every level below Thorough.
        Assert.That(TurnReasoningPolicy.ResolveTurnEffort(ReasoningEffortLevel.Lowest, isStuck: true, escalateDeep: false, autoEffortBump: true), Is.EqualTo(ReasoningEffortLevel.Medium));
    }

    [Test]
    public void VoiceEffortCommands_LandOnTheThreeLevels()
    {
        var max = VoiceCommandParsers.ParseEffortVoiceCommand("set effort to max");
        Assert.That(max, Is.Not.Null);
        Assert.That(max!.Level!.Value.Folded(), Is.EqualTo(ReasoningEffortLevel.High));
        var low = VoiceCommandParsers.ParseEffortVoiceCommand("low reasoning effort");
        Assert.That(low!.Level!.Value.Folded(), Is.EqualTo(ReasoningEffortLevel.Lowest));
    }

    /// <summary>A settings.json an older version wrote with every removed or automatic setting turned the other way.</summary>
    private const string OldSettingsJson = """
        {
          "ProviderChoice": "OpenAI",
          "ReasoningEffort": "Max",
          "WakeWord": "hey benson",
          "SttMode": "Groq",
          "ParakeetModelChoice": "MultilingualV3",
          "ScreenshotHistoryTurns": 10,
          "PreferActiveWindowCrop": true,
          "EnablePrivacyShield": false,
          "ExcludedPrivacyApps": "1Password, mybank.com",
          "EnableShellAndScripts": true,
          "AllowShellCommands": false,
          "UseSileroVad": false,
          "SystemAudioBufferSeconds": 180,
          "AutoEffortBump": false,
          "UseOpenAIFastMode": true,
          "OpenAIFastModel": "gpt-5-turbo-custom",
          "AnthropicFastModel": "claude-custom",
          "ConfirmSends": false,
          "RequireVoiceConfirmation": true,
          "GuardUnrequestedLinks": false,
          "HighResScreenshots": true,
          "PreferBuiltInMicOverBluetooth": false,
          "ShowDeveloperControls": true,
          "CompletionCheckMode": "model",
          "ScreenshotEveryTurn": false,
          "SnapNearMissClicks": false,
          "NumberedMarksForCustomModels": true,
          "UseDeepEscalation": true,
          "UseLocalAddresseeFilter": false,
          "RequireWakeWordDuringMedia": false,
          "PauseListeningWhenLocked": false,
          "SomeFutureSetting": { "nested": [1, 2, 3] },
          "CommandBarHotkey": "HyperSpace",
          "VoiceReplyChoice": "Clear"
        }
        """;

    [Test]
    public void OldSavedValues_LoadAndAreIgnored()
    {
        var path = WriteSettings(OldSettingsJson);
        var state = StateFrom(path);

        // Settings that remain keep their values.
        Assert.That(state.ProviderChoice, Is.EqualTo(LLMProviderChoice.OpenAI));
        Assert.That(state.WakeWord, Is.EqualTo("hey benson"));
        Assert.That(state.VoiceReplyChoice, Is.EqualTo(DarianVoiceChoice.Clear));
        Assert.That(state.AllowShellCommands, Is.False, "Terminal and script commands keeps its own saved value");
        Assert.That(state.CommandBarHotkey, Is.EqualTo(CommandBarHotkey.AltSpace), "an unknown hotkey reads as the default");

        // Automatic behaviour ignores what was saved.
        Assert.That(state.ReasoningEffort, Is.EqualTo(ReasoningEffortLevel.High));
        Assert.That(state.SttMode, Is.EqualTo(STTProviderMode.Earlybird));
        Assert.That(state.EnablePrivacyShield, Is.True);
        Assert.That(state.ExcludedAppNameSet(), Does.Contain("1password"), "the hidden list always applies");
        Assert.That(state.UseSileroVad, Is.True);
        Assert.That(state.PreferBuiltInMicOverBluetooth, Is.True);
        Assert.That(state.PauseListeningWhenLocked, Is.True);
        Assert.That(state.RequireWakeWordDuringMedia, Is.True);
        Assert.That(state.UseLocalAddresseeFilter, Is.True);
        Assert.That(state.GuardUnrequestedLinks, Is.True);
        Assert.That(state.ConfirmSends, Is.True, "sending follows Confirm before risky actions");
        Assert.That(state.SystemAudioBufferSeconds, Is.EqualTo(90));
        Assert.That(state.ScreenshotHistoryTurns, Is.EqualTo(3));
        Assert.That(state.UseDeepEscalation, Is.True, "effort is Thorough");
        Assert.That(state.OpenAIFastModel, Is.EqualTo(AppSettings.TunedOpenAIModel), "a typed model never replaces the tuned one");
        Assert.That(state.AnthropicFastModel, Is.EqualTo(AppSettings.TunedAnthropicModel));

        // Saving writes none of the retired fields back.
        state.WakeWord = "benson";
        var saved = File.ReadAllText(path);
        foreach (var retired in new[]
                 {
                     "SttMode", "ParakeetModelChoice", "ScreenshotHistoryTurns", "PreferActiveWindowCrop", "EnablePrivacyShield",
                     "EnableShellAndScripts", "UseSileroVad", "SystemAudioBufferSeconds", "AutoEffortBump", "UseOpenAIFastMode",
                     "OpenAIFastModel", "AnthropicFastModel", "ConfirmSends", "GuardUnrequestedLinks", "HighResScreenshots",
                     "PreferBuiltInMicOverBluetooth", "ShowDeveloperControls", "CompletionCheckMode", "ScreenshotEveryTurn",
                     "SnapNearMissClicks", "NumberedMarksForCustomModels", "UseDeepEscalation", "UseLocalAddresseeFilter",
                     "RequireWakeWordDuringMedia", "PauseListeningWhenLocked", "SomeFutureSetting"
                 })
        {
            Assert.That(saved, Does.Not.Contain($"\"{retired}\""), $"{retired} must not be written back");
        }
        using var doc = JsonDocument.Parse(saved);
        Assert.That(doc.RootElement.GetProperty("RequireVoiceConfirmation").GetBoolean(), Is.True);
    }

    [Test]
    public void ConfirmSends_FollowsConfirmBeforeRiskyActions_ButWebContentAlwaysAsks()
    {
        var state = StateFrom(Path.Combine(_dir, "sends.json"));
        state.RequireVoiceConfirmation = true;
        Assert.That(state.ConfirmSends, Is.True);
        state.RequireVoiceConfirmation = false;
        Assert.That(state.ConfirmSends, Is.False);

        var untainted = SafetyGate.EvaluateRisk(
            new ActionStep { Op = "key", Key = "return" },
            frontmostApp: "Slack",
            webTainted: false,
            outbound: new SafetyOutboundContext(RecentTypedText: "See you at 5", WindowTitle: "Alice - Slack", ConfirmSends: state.ConfirmSends));
        Assert.That(untainted is null || !SafetyGate.ShouldAsk(untainted, confirmationsEnabled: false), Is.True, "no ask when risky-action confirmations are off");

        var tainted = SafetyGate.EvaluateRisk(
            new ActionStep { Op = "key", Key = "return" },
            frontmostApp: "Slack",
            webTainted: true,
            outbound: new SafetyOutboundContext(RecentTypedText: "Here is the code", WindowTitle: "Alice - Slack", ConfirmSends: state.ConfirmSends));
        Assert.That(tainted, Is.Not.Null);
        Assert.That(SafetyGate.ShouldAsk(tainted!, confirmationsEnabled: false), Is.True, "content from the web or messages still asks");
    }

    [TestCase("{")]
    [TestCase("[]")]
    [TestCase("null")]
    [TestCase("{\"EnableChimes\": \"yes\"}")]
    public void BrokenFiles_FallBackToDefaults(string json)
    {
        var loaded = SettingsStore.Load(WriteSettings(json));
        Assert.That(loaded.ReasoningEffort, Is.EqualTo(ReasoningEffortLevel.Lowest));
        Assert.That(loaded.RequireVoiceConfirmation, Is.True);
    }

    [Test]
    public void MissingFile_AndMissingFields_UseDefaults()
    {
        var missing = SettingsStore.Load(Path.Combine(_dir, "nope.json"));
        Assert.That(missing.ExcludedPrivacyApps, Is.EqualTo(AppSettings.DefaultExcludedApps));
        var empty = SettingsStore.Load(WriteSettings("{}"));
        Assert.That(empty.AllowShellCommands, Is.True);
        Assert.That(empty.StatusPillPlacement, Is.EqualTo("topCenter"));
        Assert.That(empty.CdpPort, Is.EqualTo(9222));
    }

    [Test]
    public void HiddenList_StoresSitesAsHosts_AndFeedsTheGuard()
    {
        var state = StateFrom(Path.Combine(_dir, "hidden.json"));
        state.ExcludedPrivacyApps = "1Password";
        Assert.That(state.AddExcludedEntry("https://online.mybank.com/x"), Is.EqualTo("online.mybank.com"));
        Assert.That(state.AddExcludedEntry("  Online.MyBank.com  "), Is.Null, "already there");
        Assert.That(state.AddExcludedEntry("Keychain, Access"), Is.EqualTo("Keychain  Access"), "a comma never splits one entry into two");
        Assert.That(state.AddExcludedEntry("   "), Is.Null);
        Assert.That(state.ExcludedEntries(), Is.EqualTo(new[] { "1Password", "online.mybank.com", "Keychain  Access" }));
        Assert.That(SensitiveSiteGuard.Shared.UserSites, Does.Contain("online.mybank.com"));
        state.RemoveExcludedEntry("ONLINE.mybank.com");
        Assert.That(state.ExcludedEntries(), Is.EqualTo(new[] { "1Password", "Keychain  Access" }));
        Assert.That(SensitiveSiteGuard.Shared.UserSites, Does.Not.Contain("online.mybank.com"));
    }
}
