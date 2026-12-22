using System.ComponentModel;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;
using Benson.Core;
using Benson.Core.Abstractions;
using Benson.Core.Brain;
using Benson.Core.MCP;
using Benson.Core.Models;
using Benson.Core.Networking;
using Benson.Core.Security;
using Benson.Core.State;
using Benson.Core.Updates;

namespace Benson.Linux.UI;

/// <summary>Everything the settings window needs from the app, as callbacks so the window stays plain UI.</summary>
internal sealed record SettingsHost(
    AppState State,
    ISecretStore Secrets,
    JarvisMemoryStore Memory,
    IAudioInputDeviceProvider Devices,
    Func<string> PlatformSummary,
    Func<IReadOnlyList<(string Key, string Value)>> Capabilities,
    Func<string> DiagnosticsText,
    Action<string> CopyToClipboard,
    Action OpenCommandBar,
    Action<bool> SetListening,
    Action NewSession,
    Action DownloadParakeet,
    Action RemoveParakeet,
    Action RetryMicrophone,
    Func<string?> MicFailure,
    Func<bool> LaunchAtLogin,
    Func<bool, bool> SetLaunchAtLogin,
    bool UpdatesInstallWhenIdle,
    Func<Task<string>> InstallGnomeShortcuts,
    Func<string> RefusedShortcuts,
    Action PreviewVoice,
    Action Quit,
    Func<string?>? PrivacyMaskingWarning = null);

/// <summary>
/// Benson's settings, grouped like the Windows app: Setup, Voice, Shortcuts, Privacy &amp; Safety, About. Only the
/// choices people need are settings; speech recognition, Privacy Shield and the rest just work (see AppState's
/// automatic behaviour). The few rarely needed switches sit in the collapsed Advanced section of Setup.
/// </summary>
internal sealed class SettingsWindow : Window
{
    private readonly SettingsHost _host;
    private readonly AppState _state;
    private readonly TabControl _tabs = new();
    private TextBlock? _keyStatus;
    private TextBlock? _voicePackStatus;
    private Button? _voicePackDownload;
    private Button? _voicePackRemove;
    private TextBlock? _micStatus;
    private TextBlock? _shortcutStatus;
    private TextBlock? _updateLine;
    private readonly List<(Control Host, TextBlock Line)> _maskingLines = [];
    private bool _disposed;

    public SettingsWindow(SettingsHost host)
    {
        _host = host;
        _state = host.State;
        Title = "Benson Settings";
        Width = 640;
        Height = 720;
        MinWidth = 520;
        MinHeight = 480;
        Background = UiKit.PanelBg;
        RequestedThemeVariant = Avalonia.Styling.ThemeVariant.Dark;
        Closing += (_, e) =>
        {
            if (_disposed) return;
            e.Cancel = true;
            Hide();
        };
        _state.PropertyChanged += OnUpdateStateChanged;
        Rebuild();
    }

    private void OnUpdateStateChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(AppState.UpdateStatus) or nameof(AppState.AvailableUpdateTag) or nameof(AppState.UpdatesAutomatically))
            Dispatcher.UIThread.Post(RefreshUpdateLine);
    }

    public void Rebuild()
    {
        int selected = Math.Max(0, _tabs.SelectedIndex);
        _maskingLines.Clear();
        _tabs.Items.Clear();
        _tabs.Items.Add(Tab("Setup", BuildSetup()));
        _tabs.Items.Add(Tab("Voice", BuildVoice()));
        _tabs.Items.Add(Tab("Shortcuts", BuildShortcuts()));
        _tabs.Items.Add(Tab("Privacy & Safety", BuildPrivacy()));
        _tabs.Items.Add(Tab("About", BuildAbout()));
        _tabs.SelectedIndex = Math.Min(selected, _tabs.Items.Count - 1);
        // The tab control is created once and only its pages are rebuilt; re-parenting it would throw.
        Content ??= new DockPanel { Margin = new Thickness(12), Children = { _tabs } };
    }

    public void ShowTab(int index)
    {
        Dispatcher.UIThread.Post(() =>
        {
            Rebuild();
            _tabs.SelectedIndex = Math.Clamp(index, 0, _tabs.Items.Count - 1);
            if (!IsVisible) Show();
            Activate();
        });
    }

    public void ToggleWindow()
    {
        Dispatcher.UIThread.Post(() =>
        {
            if (IsVisible) Hide();
            else ShowTab(_tabs.SelectedIndex);
        });
    }

    private static TabItem Tab(string header, Control content) => new()
    {
        Header = new TextBlock { Text = header, FontSize = 13 },
        Content = new ScrollViewer { Content = new StackPanel { Margin = new Thickness(0, 10, 6, 10), Children = { content } } }
    };

    // ---------------- Setup ----------------

    private Control BuildSetup()
    {
        var stack = new StackPanel();
        if (!_state.HasUsablePrimaryProvider)
        {
            stack.Children.Add(UiKit.Section("Welcome to Benson",
                UiKit.Text("Add a model provider key below. Benson uses your own key, so you pay the provider directly and nothing to Benson. Claude Haiku 5.5 from Anthropic is recommended.", 12, UiKit.Muted, wrap: true),
                UiKit.Text(_host.PlatformSummary(), 12, UiKit.Accent, wrap: true)));
        }

        var providers = new (LLMProviderChoice, string)[]
        {
            (LLMProviderChoice.Anthropic, "Anthropic (recommended)"),
            (LLMProviderChoice.OpenAI, "OpenAI"),
            (LLMProviderChoice.OpenRouter, "OpenRouter"),
            (LLMProviderChoice.Custom, "Custom / local (advanced)")
        };
        var providerCombo = UiKit.Combo(providers, _state.ProviderChoice == LLMProviderChoice.Auto ? LLMProviderChoice.Anthropic : _state.ProviderChoice, v =>
        {
            _state.ProviderChoice = v;
            Dispatcher.UIThread.Post(Rebuild);
        });

        var account = _state.ProviderChoice switch
        {
            LLMProviderChoice.OpenAI => SecretAccount.OpenAI,
            LLMProviderChoice.OpenRouter => SecretAccount.OpenRouter,
            LLMProviderChoice.Custom => SecretAccount.Custom,
            _ => SecretAccount.Anthropic
        };
        var keyBox = new TextBox { PasswordChar = '\u2022', Watermark = "Paste your API key", MinWidth = 280, FontSize = 12 };
        _keyStatus = UiKit.Text(_host.Secrets.Exists(account) ? "A key is saved in your keyring." : "No key saved yet.", 11.5, UiKit.Muted, wrap: true);
        var save = UiKit.Button("Save key", () => _ = SaveKeyAsync(account, keyBox), primary: true);
        var remove = UiKit.Button("Remove", () =>
        {
            _host.Secrets.Delete(account);
            _state.RefreshSecretStatus();
            _keyStatus!.Text = "Key removed.";
        }, destructive: true);
        var keyRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Children = { keyBox, save, remove } };

        var providerSection = UiKit.Section("Model provider",
            UiKit.Row("Provider", providerCombo),
            keyRow,
            _keyStatus);
        var providerRows = (StackPanel)providerSection.Child!;
        switch (_state.ProviderChoice)
        {
            case LLMProviderChoice.OpenRouter:
                providerRows.Children.Add(UiKit.Row("Model", TextField(_state.OpenRouterModelId, v => _state.OpenRouterModelId = v),
                    "The OpenRouter model ID, for example anthropic/claude-haiku-5.5."));
                break;
            case LLMProviderChoice.Custom:
                providerRows.Children.Add(UiKit.Row("Model", TextField(_state.CustomModelId, v => _state.CustomModelId = v), "The model ID your endpoint expects."));
                providerRows.Children.Add(UiKit.Row("Base URL", TextField(_state.CustomBaseUrl, v => _state.CustomBaseUrl = v),
                    "An OpenAI-compatible endpoint, for example http://localhost:11434/v1 for Ollama."));
                break;
            default:
                // Anthropic and OpenAI use the model Benson is tuned for.
                providerRows.Children.Add(UiKit.Row("Model", UiKit.Text(TunedModelName(_state.ProviderChoice), 12, UiKit.Muted), "The model Benson is tuned for."));
                break;
        }
        stack.Children.Add(providerSection);
        stack.Children.Add(MaskingLine(inSection: true));

        var effort = UiKit.Combo(CoreEnumExtensions.SettingLevels.Select(l => (l, l.DisplayName())), _state.ReasoningEffort.Folded(), v => _state.ReasoningEffort = v);
        effort.Name = "EffortCombo";
        stack.Children.Add(UiKit.Section("Behaviour",
            UiKit.Row("Effort", effort, "Fast acts right away. Balanced thinks a little first. Thorough thinks carefully, sends hard steps to the deep model and costs more."),
            UiKit.Row("Show the bar when idle", UiKit.Toggle(_state.AlwaysShowCommandBar, v => _state.AlwaysShowCommandBar = v), "The resting \"Ask Benson\" bar at the top of the screen."),
            UiKit.Row("Bar position", UiKit.Combo(new[] { ("topLeft", "Left"), ("topCenter", "Center"), ("topRight", "Right") }, _state.StatusPillPlacement, v => _state.StatusPillPlacement = v),
                "The bar stays where you put it here."),
            UiKit.Row("Launch at login", UiKit.Toggle(_host.LaunchAtLogin(), v => _host.SetLaunchAtLogin(v)), "Adds Benson to your desktop's autostart."),
            UiKit.Row("Daily spending limit", UiKit.Combo(DailyLimitChoices(), _state.DailySpendLimitUsd, v => _state.DailySpendLimitUsd = v),
                $"Benson stops for the day once paid models reach this. A command that passes {SpendingGuard.FormatUsd(SpendingGuard.FirstCommandCheckpointUsd)} asks first.")));

        stack.Children.Add(BuildAdvanced());

        if (!_state.HasCompletedOnboarding)
        {
            if (_state.ShouldAskAboutUpdates)
            {
                Border question = null!;
                question = UiKit.Section(UpdateText.Question, UpdateQuestionWindow.Answers(yes =>
                {
                    _state.UpdateQuestionAsked = true;
                    _state.UpdatesAutomatically = yes;
                    question.IsVisible = false;
                }));
                question.Name = "UpdateQuestion";
                stack.Children.Add(question);
            }
            stack.Children.Add(UiKit.Button("Finish setup", () =>
            {
                // Setup without an answer is a no, and Benson does not ask again.
                if (_state.CanUpdateItself) _state.UpdateQuestionAsked = true;
                _state.HasCompletedOnboarding = true;
                Hide();
                _host.OpenCommandBar();
            }, primary: true));
        }
        return stack;
    }

    private static string TunedModelName(LLMProviderChoice provider) =>
        provider == LLMProviderChoice.OpenAI ? "GPT-6 Luna" : "Claude Haiku 5.5";

    /// <summary>
    /// The one Advanced section: the stop shortcut, terminal commands and the browser bridge. Collapsed, and its open
    /// state is not saved.
    /// </summary>
    private Control BuildAdvanced()
    {
        var body = new StackPanel
        {
            Spacing = 8,
            Margin = new Thickness(0, 8, 0, 0),
            Children =
            {
                UiKit.Row("Stop shortcut", UiKit.Combo(Enum.GetValues<AbortHotkey>().Select(h => (h, h.DisplayName())), _state.AbortHotkey, v => _state.AbortHotkey = v),
                    "Esc twice always works on X11."),
                UiKit.Row("Terminal and script commands", UiKit.Toggle(_state.AllowShellCommands, v => _state.AllowShellCommands = v),
                    "Lets Benson run short bash commands in a clean environment; risky ones always ask. Its own app and tab shortcuts always work."),
                UiKit.Row("Use the browser's debugging port", UiKit.Toggle(_state.EnableBrowserCdp, v => _state.EnableBrowserCdp = v),
                    "Faster tab switching and page reading in Chrome or Chromium started with --remote-debugging-port. Benson finds the port itself. Local only.")
            }
        };
        return new Border
        {
            Background = UiKit.CardBg,
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(14, 10),
            Margin = new Thickness(0, 0, 0, 10),
            Child = new Expander
            {
                Name = "AdvancedSection",
                Header = UiKit.Text("Advanced", 13.5, UiKit.White, FontWeight.SemiBold),
                IsExpanded = false,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                Content = body
            }
        };
    }

    /// <summary>The offered daily limits, plus a saved value that is not one of them.</summary>
    private IEnumerable<(double, string)> DailyLimitChoices()
    {
        var values = SpendingGuard.DailyLimitChoicesUsd.ToList();
        if (!values.Contains(_state.DailySpendLimitUsd)) values.Add(_state.DailySpendLimitUsd);
        return values.Order().Select(v => (v, SpendingGuard.FormatUsd(v)));
    }

    private static TextBox TextField(string value, Action<string> onCommit)
    {
        var box = new TextBox { Text = value, MinWidth = 260, FontSize = 12 };
        box.LostFocus += (_, _) =>
        {
            string v = (box.Text ?? string.Empty).Trim();
            if (v.Length > 0 && v != value) onCommit(v);
        };
        return box;
    }

    private async Task SaveKeyAsync(SecretAccount account, TextBox keyBox)
    {
        string key = (keyBox.Text ?? string.Empty).Trim();
        if (key.Length == 0) return;
        keyBox.Text = string.Empty;
        _keyStatus!.Text = "Saving to your keyring...";
        bool saved = await Task.Run(() => _host.Secrets.Save(key, account));
        if (!saved)
        {
            _keyStatus.Text = "Could not save the key. Benson stores keys only in the desktop keyring (GNOME Keyring or KWallet); install and unlock one, or start Benson with BENSON_API_KEY set.";
            return;
        }
        _state.RefreshSecretStatus();
        var target = account switch
        {
            SecretAccount.OpenAI => ApiKeyValidationTarget.OpenAI,
            SecretAccount.OpenRouter => ApiKeyValidationTarget.OpenRouter,
            SecretAccount.Custom => ApiKeyValidationTarget.Custom(_state.CustomBaseUrl),
            _ => ApiKeyValidationTarget.Anthropic
        };
        _keyStatus.Text = "Saved. Checking it with the provider...";
        try
        {
            var result = await ApiKeyValidator.ValidateAsync(target, key);
            _keyStatus.Text = result.Note;
        }
        catch
        {
            _keyStatus.Text = "Key saved.";
        }
    }

    // ---------------- Voice ----------------

    private Control BuildVoice()
    {
        var stack = new StackPanel();
        var wake = UiKit.Combo(new[] { ("benson", "Benson"), ("hey benson", "Hey Benson") }, _state.WakeWord.ToLowerInvariant() == "hey benson" ? "hey benson" : "benson", v => _state.WakeWord = v);
        stack.Children.Add(UiKit.Section("Listening",
            UiKit.Row("Listen for the wake word", UiKit.Toggle(_state.IsWakeListeningEnabled, v => _host.SetListening(v)), "Listening pauses by itself while the computer is locked or asleep."),
            UiKit.Row("Wake phrase", wake, "\"Hey Benson\" wakes less often when people only mention the name."),
            UiKit.Row("Chimes", UiKit.Toggle(_state.EnableChimes, v => _state.EnableChimes = v))));

        // Speech recognition picks itself: Earlybird hears the wake phrase and the voice pack transcribes commands.
        _voicePackStatus = UiKit.Text(VoicePackLine(), 11.5, UiKit.Muted, wrap: true);
        _voicePackDownload = UiKit.Button("Download voice pack", _host.DownloadParakeet, primary: true);
        _voicePackRemove = UiKit.Button("Remove", _host.RemoveParakeet, destructive: true);
        SyncVoicePackButtons();
        stack.Children.Add(UiKit.Section("Speech recognition",
            UiKit.Text("Speech is recognized on this computer. Earlybird hears the wake phrase; the voice pack (Parakeet, in your language) writes down what you say, and Silero speech detection ignores noise.", 12, UiKit.Muted, wrap: true),
            _voicePackStatus,
            new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 6,
                Children = { _voicePackDownload, _voicePackRemove }
            }));

        var devices = new List<(string, string)> { (string.Empty, "System default") };
        try { devices.AddRange(_host.Devices.GetInputDevices().Select(d => (d.Id, d.Name + (d.IsDefault ? " (default)" : string.Empty)))); } catch { }
        _micStatus = UiKit.Text(_host.MicFailure() ?? "Microphone ready.", 11.5, _host.MicFailure() is null ? UiKit.Muted : UiKit.ErrorText, wrap: true);
        stack.Children.Add(UiKit.Section("Microphone",
            UiKit.Row("Input", UiKit.Combo(devices, _state.SelectedAudioInputDeviceId ?? string.Empty, v => _state.SelectedAudioInputDeviceId = v.Length == 0 ? null : v),
                "The built-in mic is used instead of a Bluetooth headset's when both are there."),
            new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Children = { UiKit.Button("Retry microphone", _host.RetryMicrophone) } },
            _micStatus));

        var voices = new (DarianVoiceChoice, string)[] { (DarianVoiceChoice.Off, "Off"), (DarianVoiceChoice.Pico, "System voice") };
        stack.Children.Add(UiKit.Section("Spoken replies",
            UiKit.Row("Read replies aloud", UiKit.Combo(voices, _state.VoiceReplyChoice == DarianVoiceChoice.Off ? DarianVoiceChoice.Off : DarianVoiceChoice.Pico, v => _state.VoiceReplyChoice = v),
                "Uses speech-dispatcher or eSpeak NG when installed."),
            new StackPanel { Orientation = Orientation.Horizontal, Children = { UiKit.Button("Preview", _host.PreviewVoice) } }));
        return stack;
    }

    private string VoicePackLine()
    {
        string note = _state.ParakeetStatusNote;
        if (_state.IsParakeetDownloading && !string.IsNullOrWhiteSpace(note)) return note;
        if (!_state.IsEarlybirdAvailable) return "The Earlybird files are missing, so Benson cannot hear the wake phrase. Reinstall Benson.";
        var choice = _state.ParakeetModelChoice;
        if (_state.IsParakeetInstalled && _state.IsSileroVadInstalled)
            return $"Ready: Earlybird + {choice.ShortName()} ({(choice == ParakeetModelChoice.EnglishV2 ? "English" : "25 languages")}).";
        if (!string.IsNullOrWhiteSpace(note)) return note;
        return $"Earlybird works now. Download the voice pack ({choice.ShortName()}, {choice.ApproxDownloadLabel()}) for full accuracy.";
    }

    private void SyncVoicePackButtons()
    {
        bool missing = AppState.NeedsVoicePack(_state.NeedsParakeet, _state.IsParakeetInstalled, _state.IsSileroVadInstalled);
        if (_voicePackDownload is not null)
        {
            _voicePackDownload.IsVisible = missing;
            _voicePackDownload.IsEnabled = !_state.IsParakeetDownloading;
        }
        if (_voicePackRemove is not null) _voicePackRemove.IsVisible = _state.IsParakeetInstalled && !_state.IsParakeetDownloading;
    }

    public void RefreshVoicePack() => Dispatcher.UIThread.Post(() =>
    {
        if (_voicePackStatus is not null) _voicePackStatus.Text = VoicePackLine();
        SyncVoicePackButtons();
    });

    public void RefreshMicStatus() => Dispatcher.UIThread.Post(() =>
    {
        if (_micStatus is null) return;
        string? f = _host.MicFailure();
        _micStatus.Text = f ?? "Microphone ready.";
        _micStatus.Foreground = f is null ? UiKit.Muted : UiKit.ErrorText;
    });

    // ---------------- Shortcuts ----------------

    private Control BuildShortcuts()
    {
        var stack = new StackPanel();
        _shortcutStatus = UiKit.Text(_host.RefusedShortcuts(), 11.5, UiKit.Amber, wrap: true);
        stack.Children.Add(UiKit.Section("Keyboard",
            UiKit.Row("Command bar", UiKit.Combo(Enum.GetValues<CommandBarHotkey>().Select(h => (h, h.DisplayName())), _state.CommandBarHotkey, v => _state.CommandBarHotkey = v),
                "Alt + Space opens the window menu in GNOME and Xfce, so Ctrl + Shift + Space is the default here. The stop shortcut is under Setup > Advanced."),
            UiKit.Row("Push to talk", UiKit.Combo(Enum.GetValues<PushToTalkTrigger>().Select(t => (t, t.DisplayName())), _state.PushToTalkTrigger, v => _state.PushToTalkTrigger = v)),
            _shortcutStatus));

        var install = UiKit.Text(string.Empty, 11.5, UiKit.Muted, wrap: true);
        stack.Children.Add(UiKit.Section("Desktop shortcuts",
            UiKit.Text("On Wayland apps cannot watch the keyboard, so the desktop runs these commands for you. GNOME can add them in one click; on other desktops add them in the keyboard settings.", 12, UiKit.Muted, wrap: true),
            Mono("benson --command-bar    open the command bar\nbenson --stop           stop Benson\nbenson --toggle-listening\nbenson --settings"),
            new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 6,
                Children =
                {
                    UiKit.Button("Add GNOME shortcuts", () => _ = Task.Run(async () =>
                    {
                        string msg = await _host.InstallGnomeShortcuts();
                        Dispatcher.UIThread.Post(() => install.Text = msg);
                    }))
                }
            },
            install));
        return stack;
    }

    /// <summary>One line, shown only while Privacy Shield (always on) cannot fully mask secrets here.</summary>
    private Control MaskingLine(bool inSection)
    {
        string? warning = _host.PrivacyMaskingWarning?.Invoke();
        var line = UiKit.Text(warning ?? string.Empty, 11.5, UiKit.Amber, wrap: true);
        Control host = inSection ? UiKit.Section("Privacy Shield", line) : line;
        host.IsVisible = warning is not null;
        _maskingLines.Add((host, line));
        return host;
    }

    public void RefreshPrivacyMasking() => Dispatcher.UIThread.Post(() =>
    {
        string? warning = _host.PrivacyMaskingWarning?.Invoke();
        foreach (var (host, line) in _maskingLines)
        {
            line.Text = warning ?? string.Empty;
            host.IsVisible = warning is not null;
        }
    });

    public void RefreshShortcutStatus() => Dispatcher.UIThread.Post(() => { if (_shortcutStatus is not null) _shortcutStatus.Text = _host.RefusedShortcuts(); });

    private static Control Mono(string text) => new Border
    {
        Background = UiKit.FieldBg,
        CornerRadius = new CornerRadius(6),
        Padding = new Thickness(10, 8),
        Child = new SelectableTextBlock { Text = text, FontFamily = new FontFamily("monospace"), FontSize = 11.5, Foreground = UiKit.White, TextWrapping = TextWrapping.Wrap }
    };

    // ---------------- Privacy ----------------

    private Control BuildPrivacy()
    {
        var stack = new StackPanel();
        var hidden = new TextBox
        {
            Name = "HiddenAppsAndSites",
            Text = string.Join(", ", _state.ExcludedEntries()),
            AcceptsReturn = false,
            TextWrapping = TextWrapping.Wrap,
            MinWidth = 300,
            FontSize = 12
        };
        // One list for apps and sites: a web address is kept as its host ("https://online.mybank.com/x" becomes
        // "online.mybank.com").
        hidden.LostFocus += (_, _) =>
        {
            _state.ExcludedPrivacyApps = NormalizedHiddenList(hidden.Text);
            hidden.Text = string.Join(", ", _state.ExcludedEntries());
        };
        stack.Children.Add(UiKit.Section("Privacy Shield",
            UiKit.Text("Always on. Benson never looks at or acts in the apps and sites below, password managers and wallets, or bank and password manager sites, and it masks password fields and keys shown on screen.", 12, UiKit.Muted, wrap: true),
            MaskingLine(inSection: false),
            UiKit.Text("Hidden apps and sites (comma separated)", 12),
            hidden));
        stack.Children.Add(UiKit.Section("Safety",
            UiKit.Row("Confirm risky actions", UiKit.Toggle(_state.RequireVoiceConfirmation, v => _state.RequireVoiceConfirmation = v),
                "Ask before deleting, buying, sending or changing settings. Anything after reading web or message content always asks.")));
        return stack;
    }

    /// <summary>The hidden list as typed, with each web address kept as its host and repeats dropped.</summary>
    internal static string NormalizedHiddenList(string? typed)
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var entries = new List<string>();
        foreach (var raw in SensitiveSites.SplitEntries(typed))
        {
            var entry = SensitiveSites.StoredEntry(raw);
            if (entry.Length > 0 && seen.Add(entry)) entries.Add(entry);
        }
        return string.Join(", ", entries);
    }

    // ---------------- About ----------------

    private Control BuildAbout()
    {
        var stack = new StackPanel();
        var caps = new StackPanel { Spacing = 4 };
        foreach (var (k, v) in _host.Capabilities())
            caps.Children.Add(UiKit.Row(k, UiKit.Text(v, 12, UiKit.Muted)));
        stack.Children.Add(UiKit.Section("This computer", UiKit.Text(_host.PlatformSummary(), 12, UiKit.Accent, wrap: true), caps));

        var copyDiag = UiKit.Button("Copy diagnostics", () => _host.CopyToClipboard(_host.DiagnosticsText()));
        var mcp = JarvisMcpServer.McpConfigSnippet(Environment.ProcessPath);
        stack.Children.Add(UiKit.Section("Diagnostics",
            UiKit.Text("Contains no keys, and what you said is reduced to word counts.", 11.5, UiKit.Muted, wrap: true),
            new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Children = { copyDiag, UiKit.Button("New session", _host.NewSession) } }));
        stack.Children.Add(UiKit.Section("Use Benson from coding agents (MCP)",
            UiKit.Text("Add this to Claude Code, Cursor or Codex to give them Benson's privacy-shielded eyes and hands:", 12, UiKit.Muted, wrap: true),
            Mono(mcp),
            new StackPanel { Orientation = Orientation.Horizontal, Children = { UiKit.Button("Copy config", () => _host.CopyToClipboard(mcp)) } }));
        string version = typeof(SettingsWindow).Assembly.GetName().Version?.ToString(3) ?? BensonInfo.Version;
        _updateLine = UiKit.Text(string.Empty, 12, UiKit.Muted, wrap: true);
        RefreshUpdateLine();
        stack.Children.Add(UiKit.Section($"Benson {version} for Linux",
            _updateLine,
            UiKit.Row(UpdateText.SwitchTitle, UiKit.Toggle(_state.UpdatesAutomatically, v => _state.UpdatesAutomatically = v), UpdateText.SwitchDetail(_host.UpdatesInstallWhenIdle)),
            UiKit.Text("MIT License. Earlybird-29M (MIT), sherpa-onnx (Apache 2.0), Avalonia (MIT), SkiaSharp (MIT), Tmds.DBus (MIT), Bouncy Castle (MIT).", 11, UiKit.Faint, wrap: true),
            new StackPanel { Orientation = Orientation.Horizontal, Children = { UiKit.Button("Quit Benson", _host.Quit, destructive: true) } }));
        return stack;
    }

    private void RefreshUpdateLine()
    {
        if (_updateLine is { } line)
            line.Text = UpdateText.Describe(_state.UpdateStatus, _state.UpdatesAutomatically, _state.AvailableUpdateTag, _host.UpdatesInstallWhenIdle);
    }

    public void DisposeWindow()
    {
        _state.PropertyChanged -= OnUpdateStateChanged;
        _disposed = true;
        try { Close(); } catch { }
    }
}
