using Avalonia;
using Avalonia.Controls;
using Avalonia.Headless;
using Avalonia.LogicalTree;
using Avalonia.Themes.Fluent;
using Benson.Core.Brain;
using Benson.Core.Models;
using Benson.Core.Security;
using Benson.Core.State;
using Benson.Linux.Platform.Audio;
using Benson.Linux.Platform.Security;
using Benson.Linux.Platform.Vision;
using Benson.Linux.UI;
using NUnit.Framework;

namespace Benson.Linux.Tests;

public sealed class HeadlessTestApp : Application
{
    public override void Initialize() => Styles.Add(new FluentTheme());

    public static AppBuilder BuildAvaloniaApp() =>
        AppBuilder.Configure<HeadlessTestApp>().UseSkia().UseHeadless(new AvaloniaHeadlessPlatformOptions { UseHeadlessDrawing = false });
}

/// <summary>Builds and drives Benson's windows on Avalonia's headless platform, so UI mistakes fail on any OS.</summary>
[TestFixture]
public sealed class UiTests
{
    private HeadlessUnitTestSession? _session;
    private string _dir = string.Empty;

    [OneTimeSetUp]
    public void Start()
    {
        _session = HeadlessUnitTestSession.StartNew(typeof(HeadlessTestApp));
        _dir = Path.Combine(Path.GetTempPath(), $"benson-ui-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_dir);
    }

    [OneTimeTearDown]
    public void Stop()
    {
        _session?.Dispose();
        try { Directory.Delete(_dir, true); } catch { }
    }

    private Task Ui(Action action) => _session!.Dispatch(action, CancellationToken.None);

    private (AppState State, GuideModeController Guide) NewState() => NewState(_dir);

    internal static (AppState State, GuideModeController Guide) NewState(string dir)
    {
        string sub = Path.Combine(dir, Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(sub);
        var state = new AppState(new InMemorySecretStore(), false, Path.Combine(sub, "settings.json"), Path.Combine(sub, "events.log"));
        var vision = new LinuxScreenVisionEngine(new FakeFrameSource(), _ => []);
        var guide = new GuideModeController(state, vision, new LinuxSoundCuePlayer(null), new Benson.Core.Headless.HeadlessOverlayHost());
        return (state, guide);
    }

    internal static TopBarWindow NewBar(AppState state, GuideModeController guide, Func<bool>? running = null, List<string>? submitted = null) =>
        new(state, guide,
            hasRunningTask: running ?? (() => false),
            onStop: () => { },
            onUndo: () => { },
            onResolveConfirmation: _ => { },
            onResume: () => { },
            onSubmit: cmd => submitted?.Add(cmd),
            onSteer: _ => { },
            onVoiceTap: () => { },
            onEndOpenSession: () => { },
            onTypingShown: () => { });

    // Every window is exercised inside one dispatch. Between dispatches the headless test harness resets
    // services, which leaves Avalonia's font cache stale once a window has rendered text; the real app runs
    // one application instance with no such reset.
    [Test]
    public async Task Windows_BuildShowAndFollowTheState()
    {
        var (state, guide) = NewState();
        var (quietState, quietGuide) = NewState();
        await Ui(() =>
        {
            // Top bar: resting bar, typing, a confirmation, an error.
            var bar = NewBar(state, guide);
            Assert.That(bar.IsVisible, Is.True, "the resting bar shows when idle");
            Assert.That(bar.Title, Is.EqualTo("Benson"));
            bar.EnterTypingMode();
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            Assert.That(bar.IsTypingMode, Is.True);
            bar.ExitTypingMode(restoreFocus: false);
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            Assert.That(bar.IsTypingMode, Is.False);
            state.Phase = JarvisPhase.Acting;
            state.LiveStatusText = "Typing";
            state.PendingConfirmation = new PendingConfirmation("Run shell: rm a b c", "Potentially destructive, privileged, or data-exfiltrating shell", "rm a b c");
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            var shown = bar.GetLogicalDescendants().OfType<TextBlock>().Where(t => t.IsEffectivelyVisible).Select(t => t.Text).ToList();
            Assert.That(shown, Does.Contain("Waiting for you"));
            Assert.That(shown, Does.Contain("Run this command?"));
            Assert.That(shown, Does.Contain("rm a b c"));
            Assert.That(shown, Does.Contain("Or just say \u201Callow\u201D or \u201Cdeny\u201D."));
            Assert.That(bar.GetLogicalDescendants().OfType<Button>().Where(b => b.IsEffectivelyVisible).Select(b => b.Content),
                Is.EquivalentTo(new[] { "Stop", "Deny", "Allow" }));
            state.PendingConfirmation = null;
            state.Phase = JarvisPhase.Error;
            state.ErrorPillLabel = "Key rejected";
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            Assert.That(bar.IsVisible, Is.True);

            // With the idle bar turned off, nothing shows until there is something to show.
            quietState.AlwaysShowCommandBar = false;
            var quiet = NewBar(quietState, quietGuide);
            Assert.That(quiet.IsVisible, Is.False);

            // Reply card follows the reply.
            var card = new ReplyCardWindow(state, () => new RectD(500, 0, 300, 44), _ => { });
            state.ShowReply("The build finished with 2 warnings.", autoHideAfter: 30, speak: false);
            card.Sync();
            Assert.That(card.IsVisible, Is.True);
            state.HideReply();
            card.Sync();
            Assert.That(card.IsVisible, Is.False);

            // Overlay draws every kind of drawing, a guide step, a confirmation spotlight and the cursor.
            var screen = bar.Screens.Primary ?? bar.Screens.All.First();
            var overlay = new OverlayWindow(screen);
            var drawings = Enum.GetValues<HUDDrawingKind>()
                .Select((k, i) => new HUDDrawing(Guid.NewGuid(), k, 100 + i * 40, 100, 300, 200, 60, 40, "label", "blue"))
                .ToList();
            Assert.That(overlay.Render(drawings, new PointD(50, 50), new GuideStepItem(Guid.NewGuid(), new RectD(10, 10, 80, 30), "Click here"), "1/3",
                new PendingConfirmation("Send", "Sends an email", "", new RectD(200, 200, 90, 30))), Is.True);
            Assert.That(overlay.Render([], null, null, string.Empty, null), Is.False);
            overlay.Show();

            // Settings opens, rebuilds and switches tabs repeatedly; windows created afterwards still work.
            string? maskingWarning = PrivacyMaskingStatus.Describe(true, tesseractInstalled: false, isWayland: false, "sudo apt install tesseract-ocr");
            var host = new SettingsHost(
                State: state,
                Secrets: new InMemorySecretStore(),
                Memory: new JarvisMemoryStore(Path.Combine(_dir, "memory.md")),
                Devices: new PulseAudioDevices(),
                PlatformSummary: () => "Session: test",
                Capabilities: () => [("Clicking and typing", "test")],
                DiagnosticsText: () => "diag",
                CopyToClipboard: _ => { },
                OpenCommandBar: () => { },
                SetListening: _ => { },
                NewSession: () => { },
                DownloadParakeet: () => { },
                RemoveParakeet: () => { },
                RetryMicrophone: () => { },
                MicFailure: () => null,
                LaunchAtLogin: () => false,
                SetLaunchAtLogin: _ => true,
                UpdatesInstallWhenIdle: true,
                InstallGnomeShortcuts: () => Task.FromResult("ok"),
                RefusedShortcuts: () => string.Empty,
                PreviewVoice: () => { },
                Quit: () => { },
                PrivacyMaskingWarning: () => maskingWarning);
            var settings = new SettingsWindow(host);
            settings.Show();
            settings.Rebuild();
            settings.Rebuild();
            for (int tab = 0; tab < 5; tab++) settings.ShowTab(tab);
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            state.ProviderChoice = LLMProviderChoice.Custom;
            settings.Rebuild();
            settings.RefreshMicStatus();
            settings.RefreshVoicePack();
            settings.RefreshShortcutStatus();
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            Assert.That(settings.IsVisible, Is.True);

            // The masking line shows in Setup and Privacy while it applies, and hides when it no longer does.
            settings.Rebuild();
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            var maskingLines = settings.GetLogicalDescendants().OfType<TextBlock>().Where(t => t.Text == maskingWarning).ToList();
            Assert.That(maskingLines, Has.Count.EqualTo(2), "one line in Setup and one in Privacy");
            maskingWarning = null;
            settings.RefreshPrivacyMasking();
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            Assert.That(maskingLines.All(t => !t.IsEffectivelyVisible || string.IsNullOrEmpty(t.Text)), Is.True);

            // Removed and automatic settings have no control; the one collapsed Advanced section holds the rest.
            state.ProviderChoice = LLMProviderChoice.Anthropic;
            settings.Rebuild();
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            var labels = settings.GetLogicalDescendants().OfType<TextBlock>().Select(t => t.Text ?? string.Empty).ToList();
            foreach (var gone in new[]
                     {
                         "Reasoning effort", "Check the screen after each task", "Pause while locked or asleep", "Engine", "Voice pack",
                         "Silero speech detection", "Prefer the built-in mic over Bluetooth", "Confirm before sending",
                         "Guard unrequested links", "Allow shell commands", "Port", "Stop", "Hidden apps (comma separated)"
                     })
            {
                Assert.That(labels, Does.Not.Contain(gone), $"\"{gone}\" must be gone");
            }
            Assert.That(labels, Does.Contain("Hidden apps and sites (comma separated)"));
            Assert.That(labels, Does.Contain("Claude Haiku 5.5"), "Anthropic uses the tuned model, not a free-text field");
            Assert.That(settings.GetLogicalDescendants().OfType<TabItem>().Select(t => (t.Header as TextBlock)?.Text),
                Is.EqualTo(new[] { "Setup", "Voice", "Shortcuts", "Privacy & Safety", "About" }));

            var effortCombo = settings.GetLogicalDescendants().OfType<ComboBox>().Single(c => c.Name == "EffortCombo");
            Assert.That(effortCombo.Items.OfType<ComboBoxItem>().Select(i => i.Content as string), Is.EqualTo(new[] { "Fast", "Balanced", "Thorough" }));

            var advanced = settings.GetLogicalDescendants().OfType<Expander>().Single(x => x.Name == "AdvancedSection");
            Assert.That(advanced.IsExpanded, Is.False, "Advanced starts collapsed");
            var advancedLabels = advanced.GetLogicalDescendants().OfType<TextBlock>().Select(t => t.Text ?? string.Empty).ToList();
            Assert.That(advancedLabels, Does.Contain("Stop shortcut"));
            Assert.That(advancedLabels, Does.Contain("Terminal and script commands"));
            Assert.That(advancedLabels, Does.Contain("Use the browser's debugging port"));
            Assert.That(advanced.GetLogicalDescendants().OfType<ToggleSwitch>().Count(), Is.EqualTo(2));

            var privacyTab = settings.GetLogicalDescendants().OfType<TabItem>().Single(t => (t.Header as TextBlock)?.Text == "Privacy & Safety");
            Assert.That(privacyTab.GetLogicalDescendants().OfType<ToggleSwitch>().Count(), Is.EqualTo(1), "only Confirm risky actions: Privacy Shield is always on");
            var voiceTab = settings.GetLogicalDescendants().OfType<TabItem>().Single(t => (t.Header as TextBlock)?.Text == "Voice");
            Assert.That(voiceTab.GetLogicalDescendants().OfType<ToggleSwitch>().Count(), Is.EqualTo(2), "Listen for the wake word and Chimes");

            // OpenRouter and Custom keep a free-text model field.
            state.ProviderChoice = LLMProviderChoice.OpenRouter;
            settings.Rebuild();
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            Assert.That(settings.GetLogicalDescendants().OfType<TextBox>().Any(b => b.Text == state.OpenRouterModelId), Is.True);
            state.ProviderChoice = LLMProviderChoice.Custom;
            settings.Rebuild();
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            Assert.That(settings.GetLogicalDescendants().OfType<TextBox>().Any(b => b.Text == state.CustomModelId), Is.True);
            Assert.That(settings.GetLogicalDescendants().OfType<TextBox>().Any(b => b.Text == state.CustomBaseUrl), Is.True);

            // The hidden list shows sites too, stored as hosts.
            state.ExcludedPrivacyApps = "1Password, online.mybank.com";
            settings.Rebuild();
            Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            var hiddenBox = settings.GetLogicalDescendants().OfType<TextBox>().Single(b => b.Name == "HiddenAppsAndSites");
            Assert.That(hiddenBox.Text, Is.EqualTo("1Password, online.mybank.com"));

            var lateOverlay = new OverlayWindow(screen);
            lateOverlay.Show();
            var lateCard = new ReplyCardWindow(state, () => null, _ => { });
            lateCard.Show();
        });
    }

    [Test]
    public void HiddenList_KeepsSitesAsHosts()
    {
        Assert.That(SettingsWindow.NormalizedHiddenList("1Password, https://online.mybank.com/x, mybank.com, MyBank.com, , Keychain Access"),
            Is.EqualTo("1Password, online.mybank.com, mybank.com, Keychain Access"));
        Assert.That(SettingsWindow.NormalizedHiddenList(""), Is.Empty);
    }
}

/// <summary>
/// Saves a picture of the real bar in each state. Opt-in:
///
///     BENSON_BAR_SNAPSHOT_DIR=/path/to/folder dotnet test linux/src/Benson.Linux.Tests --filter BarSnapshotTests
/// </summary>
[TestFixture]
public sealed class BarSnapshotTests
{
    [Test]
    public async Task SaveTheBarInEveryState()
    {
        string? folder = Environment.GetEnvironmentVariable("BENSON_BAR_SNAPSHOT_DIR");
        if (string.IsNullOrEmpty(folder)) Assert.Ignore("Set BENSON_BAR_SNAPSHOT_DIR to save pictures of the bar.");
        Directory.CreateDirectory(folder!);
        string dir = Path.Combine(Path.GetTempPath(), $"benson-bar-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        try
        {
            using var session = HeadlessUnitTestSession.StartNew(typeof(HeadlessTestApp));
            await session.Dispatch(() =>
            {
                Save("ready", _ => { });
                Save("mic-off", s => s.IsWakeListeningEnabled = false);
                Save("open-mic", s => { s.IsWakeListeningEnabled = true; s.IsSessionAwake = true; });
                Save("listening", s => { s.Phase = JarvisPhase.Listening; s.VoiceMeter.Update(0.6f); });
                Save("thinking", s => s.Phase = JarvisPhase.Thinking);
                Save("working", s => { s.Phase = JarvisPhase.Acting; s.LiveStatusText = "Clicking"; });
                Save("paused", s => { s.Phase = JarvisPhase.Acting; s.PausedByUserTakeover = true; });
                Save("error", s => { s.Phase = JarvisPhase.Error; s.ErrorPillLabel = "Offline"; });
                Save("confirm", s => { s.Phase = JarvisPhase.Confirming; s.PendingConfirmation = new PendingConfirmation("Send in Slack: design team", "This sends this message", "See you all at six"); });
                Save("confirm-command", s => { s.Phase = JarvisPhase.Confirming; s.PendingConfirmation = new PendingConfirmation("Run shell: rm -rf ~/old", "Potentially destructive, privileged, or data-exfiltrating shell", "rm -rf ~/old\n" + string.Join('\n', Enumerable.Range(1, 9).Select(i => $"echo step {i}"))); });
            }, CancellationToken.None);
        }
        finally
        {
            Directory.Delete(dir, true);
        }

        void Save(string name, Action<AppState> apply)
        {
            var (state, guide) = UiTests.NewState(dir);
            var bar = UiTests.NewBar(state, guide);
            apply(state);
            for (int i = 0; i < 12; i++)
            {
                Thread.Sleep(40);
                Avalonia.Threading.Dispatcher.UIThread.RunJobs();
            }
            var picture = bar.CaptureRenderedFrame();
            Assert.That(picture, Is.Not.Null, name);
            picture!.Save(Path.Combine(folder!, $"linux-{name}.png"));
            bar.DisposeBar();
        }
    }
}
