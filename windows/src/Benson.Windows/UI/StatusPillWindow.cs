using System.ComponentModel;
using Benson.Core.Brain;
using Benson.Core.Models;
using Benson.Core.Security;
using Benson.Core.State;
using Wpf = System.Windows;
using WpfControls = System.Windows.Controls;
using WpfInput = System.Windows.Input;
using WpfInterop = System.Windows.Interop;
using WpfMedia = System.Windows.Media;
using WpfShapes = System.Windows.Shapes;
using WpfThreading = System.Windows.Threading;

namespace Benson.Windows.UI;

/// <summary>
/// Unified Morphing Top Bar (a persistent pure-black capsule with Benson's mark and action verbs):
/// - Mode 1 (Ready / Open-Mic): 276×36 pure-black capsule with the mark as the microphone button,
///   "Ask Benson..." inline trigger, and CommandBarHotkey keycap hint
/// - Mode 2 (Typing / Steering): widens cleanly to 492 (456×46 inner bar), takes focus with saved foreground HWND
///   restoration, 30-entry secret-filtered history, voice handoff, and forced capture exclusion while typing
/// - Mode 3 (Working / Paused / Error / Confirm / Guide / Undo): 36px pure-black capsule with the mark
///   moving to match the state, click-to-steer during Thinking/Acting, Resume / Stop [■] / Dismiss [×],
///   Guide Mode bar, Undo chip, SafetyGate confirmation popover (below amber header bar), and Mini-PiP card
/// - Isolated VoiceMeterState subscription drives only the mark's rings (~15-20 Hz, 0% CPU in silence)
/// </summary>
public sealed class StatusPillWindow : Wpf.Window, IDisposable
{
    /// <summary>Wide enough for the confirm card and its shadow. A narrower window cuts off both.</summary>
    public const double PillWindowWidth = 384.0;
    public const double TypingWindowWidth = 492.0;

    /// <summary>Width of the resting and working bar. The reply card uses the same width.</summary>
    internal const double ReadyBarWidth = 276.0;
    private const double MarkSize = 30.0;
    /// <summary>With the 0.9 border this leaves the mark the same gap at the bar's end as above and below it.</summary>
    private const double MarkInset = (CompactBarHeight - MarkSize) / 2 - 0.9;
    private const double TypingBarWidth = 456.0;
    private const double CompactBarHeight = 36.0;
    private const double TypingBarHeight = 46.0;
    private const int MaxHistoryCount = 30;

    private static readonly string[] ExamplePlaceholders =
    [
        "Try: \"Open YouTube and search lo-fi beats\"",
        "Try: \"Summarize what is on my screen\"",
        "Try: \"Tile this window to the left half\"",
        "Try: \"Remind me in 10 minutes to check the build\"",
        "Try: \"Find the download button and circle it\"",
        "Try: \"Read this page and list the key points\""
    ];

    private static readonly TimeSpan ConfirmationClickCooldown = TimeSpan.FromMilliseconds(300);

    // Frozen brushes (zero per-sync / per-hover allocations)
    private static readonly WpfMedia.SolidColorBrush ReadyBorderDormantBrush = WpfHelpers.HexBrush("#1FFFFFFF");
    private static readonly WpfMedia.SolidColorBrush ReadyBorderOpenMicBrush = WpfHelpers.HexBrush("#4D5BC7FF");
    private static readonly WpfMedia.SolidColorBrush ReadyPromptIdleBrush = WpfHelpers.HexBrush("#99FFFFFF");
    private static readonly WpfMedia.SolidColorBrush ReadyPromptHoverBrush = WpfHelpers.HexBrush("#EBFFFFFF");
    private static readonly WpfMedia.SolidColorBrush WorkingBorderNormalBrush = WpfHelpers.HexBrush("#24FFFFFF");
    private static readonly WpfMedia.SolidColorBrush WorkingBorderAmberBrush = WpfHelpers.HexBrush("#66FFB340");
    private static readonly WpfMedia.SolidColorBrush WorkingBorderErrorBrush = WpfHelpers.HexBrush("#66FF5A5F");
    private static readonly WpfMedia.SolidColorBrush ErrorTextBrush = WpfHelpers.HexBrush("#FFFFB4B7");
    private static readonly WpfMedia.SolidColorBrush SendDisabledBrush = WpfHelpers.HexBrush("#52FFFFFF");

    // Frozen vector geometries for a crisp 12×12 microphone glyph
    private static readonly WpfMedia.Geometry MicCapsuleGeometry = WpfHelpers.Freeze(
        WpfMedia.Geometry.Parse("M 6,1 C 6.94,1 7.7,1.76 7.7,2.7 V 5.1 C 7.7,6.04 6.94,6.8 6,6.8 C 5.06,6.8 4.3,6.04 4.3,5.1 V 2.7 C 4.3,1.76 5.06,1 6,1 Z"));
    private static readonly WpfMedia.Geometry MicCradleGeometry = WpfHelpers.Freeze(
        WpfMedia.Geometry.Parse("M 2.8,5.2 A 3.2,3.2 0 0 0 9.2,5.2 M 6,8.4 V 10.7 M 4.1,10.7 H 7.9"));

    private readonly AppState _appState;
    private readonly GuideModeController _guide;
    private readonly Func<bool> _hasRunningTask;
    private readonly Action _onEmergencyStop;
    private readonly Action _onStopRecording;
    private readonly Action _onUndoLastTask;
    private readonly Action<string?> _onFocusPipTab;
    private readonly Action<bool> _onResolveConfirmation;
    private readonly Action? _onResumeFromPause;
    private readonly Action<string>? _onSubmitCommand;
    private readonly Action<string>? _onSteerCommand;
    private readonly Action? _onVoiceTap;
    private readonly Action? _onEndOpenSession;
    private readonly Action? _onTypingShownCue;

    private readonly WpfThreading.DispatcherTimer _hideDebounceTimer;

    // Root container
    private readonly WpfControls.StackPanel _rootStack;

    // Mode 1: Ready / Open-Mic bar
    private readonly WpfControls.Border _readyBar;
    private readonly WpfControls.Border _readyMicButton;
    private readonly BensonMarkView _readyMark = new(MarkSize);
    private readonly WpfControls.TextBlock _readyPromptText;
    private readonly WpfControls.Border _readyHotkeyHintBorder;
    private readonly WpfControls.TextBlock _readyHotkeyHintText;

    // Mode 2: Typing / Steering bar
    private readonly WpfControls.Border _typingBar;
    private readonly WpfShapes.Path _typingNormalIcon;
    private readonly WpfShapes.Path _typingSteerIcon;
    private readonly WpfControls.TextBox _inputBox;
    private readonly WpfControls.TextBlock _inputPlaceholder;
    private readonly WpfControls.Button _sendButton;

    // Mode 3: Working bar
    private readonly WpfControls.Border _statusPill;
    private readonly BensonMarkView _workingMark = new(MarkSize);
    private readonly WpfControls.Border _statusClickArea;
    private readonly WpfShapes.Ellipse _recDot;
    private readonly WpfControls.TextBlock _statusText;
    private readonly WpfControls.Button _resumeButton;
    private readonly WpfControls.Button _stopButton;
    private readonly WpfControls.Button _dismissErrorButton;

    // Guide / Undo / Mini-PiP / Confirm
    private readonly WpfControls.Border _guidePill;
    private readonly WpfControls.TextBlock _guideStepText;

    private readonly WpfControls.Button _undoChipButton;
    private readonly WpfControls.TextBlock _undoDotText;
    private readonly WpfControls.TextBlock _undoSummaryText;

    private readonly WpfControls.Button _pipCardButton;
    private readonly WpfControls.TextBlock _pipTitleText;
    private readonly WpfControls.Image _pipImage;

    private readonly WpfControls.Border _confirmCard;
    private readonly WpfControls.TextBlock _confirmTitle;
    private readonly WpfControls.TextBlock _confirmMessage;
    private readonly WpfControls.Border _confirmDetailBox;
    private readonly WpfControls.TextBlock _confirmDetail;
    private readonly WpfControls.TextBlock _confirmVoiceHint;

    // Typing & command history state
    private readonly List<string> _history = [];
    private int? _historyIndex;
    private int _placeholderIndex;
    private string _draftBeforeHistory = string.Empty;
    private IntPtr _previousHwnd;
    private volatile bool _isTypingMode;
    private bool _suppressDeactivate;

    // Visual & dodge state
    private bool _isOpenMicVisual;
    private bool _isMicHovered;
    private int _dodgeDepth;
    private RectD _dodgedFrame;
    private PendingConfirmation? _lastConfirmation;
    private DateTime _confirmShownAtUtc;
    private bool _disposed;
    private byte[]? _lastPipBytes;
    private string? _activePipTabId;

    public bool IsTypingMode => _isTypingMode;

    public StatusPillWindow(
        AppState appState,
        GuideModeController guide,
        Func<bool> hasRunningTask,
        Action onEmergencyStop,
        Action onStopRecording,
        Action onUndoLastTask,
        Action<string?> onFocusPipTab,
        Action<bool> onResolveConfirmation,
        Action? onResumeFromPause = null,
        Action<string>? onSubmitCommand = null,
        Action<string>? onSteerCommand = null,
        Action? onVoiceTap = null,
        Action? onEndOpenSession = null,
        Action? onTypingShownCue = null)
    {
        _appState = appState;
        _guide = guide;
        _hasRunningTask = hasRunningTask;
        _onEmergencyStop = onEmergencyStop;
        _onStopRecording = onStopRecording;
        _onUndoLastTask = onUndoLastTask;
        _onFocusPipTab = onFocusPipTab;
        _onResolveConfirmation = onResolveConfirmation;
        _onResumeFromPause = onResumeFromPause;
        _onSubmitCommand = onSubmitCommand;
        _onSteerCommand = onSteerCommand;
        _onVoiceTap = onVoiceTap;
        _onEndOpenSession = onEndOpenSession;
        _onTypingShownCue = onTypingShownCue;

        Title = "Benson";
        Width = PillWindowWidth;
        SizeToContent = Wpf.SizeToContent.Height;
        AllowsTransparency = true;
        WindowStyle = Wpf.WindowStyle.None;
        Background = WpfHelpers.TransparentBrush;
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        ResizeMode = Wpf.ResizeMode.NoResize;
        Focusable = false;

        WpfHelpers.ApplyOverlayWindowStyles(this, clickThrough: false, noActivate: true);
        WpfHelpers.SetStealthExcludeFromCapture(this, _appState.StealthOnScreenShare);

        // 1. Mode 1: Ready / Open-Mic bar
        (_readyBar, _readyMicButton, _readyPromptText, _readyHotkeyHintBorder, _readyHotkeyHintText) = BuildReadyBar();

        // 2. Mode 2: Typing / Steering bar
        (_typingBar, _typingNormalIcon, _typingSteerIcon, _inputBox, _inputPlaceholder, _sendButton) = BuildTypingBar();

        // 3. Mode 3: Working status bar
        (_statusPill, _statusClickArea, _recDot, _statusText, _resumeButton, _stopButton, _dismissErrorButton) = BuildStatusPill();

        // 4. Guide mode bar
        (_guidePill, _guideStepText) = BuildGuidePill();

        // 5. Undo chip
        (_undoChipButton, _undoDotText, _undoSummaryText) = BuildUndoChip();

        // 6. Mini-PiP card
        (_pipCardButton, _pipTitleText, _pipImage) = BuildPipCard();

        // 7. Confirm popover card
        (_confirmCard, _confirmTitle, _confirmMessage, _confirmDetailBox, _confirmDetail, _confirmVoiceHint) = BuildConfirmCard();

        _rootStack = new WpfControls.StackPanel
        {
            Orientation = WpfControls.Orientation.Vertical,
            HorizontalAlignment = Wpf.HorizontalAlignment.Center,
            Margin = new Wpf.Thickness(18, 4, 18, 28)
        };
        _rootStack.Children.Add(_readyBar);
        _rootStack.Children.Add(_typingBar);
        _rootStack.Children.Add(_statusPill);
        _rootStack.Children.Add(_guidePill);
        _rootStack.Children.Add(_undoChipButton);
        _rootStack.Children.Add(_confirmCard);
        _rootStack.Children.Add(_pipCardButton);

        Content = _rootStack;

        _hideDebounceTimer = new WpfThreading.DispatcherTimer(WpfThreading.DispatcherPriority.Normal, Dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(220)
        };
        _hideDebounceTimer.Tick += (_, _) =>
        {
            _hideDebounceTimer.Stop();
            if (_disposed) return;
            if (!IsActiveState())
            {
                if (IsVisible) Hide();
            }
        };

        Deactivated += (_, _) =>
        {
            if (!_disposed && !_suppressDeactivate && _isTypingMode)
                ExitTypingMode(restoreFocus: false);
        };
        Closing += (_, e) =>
        {
            if (!_disposed)
            {
                e.Cancel = true;
                if (_isTypingMode)
                    ExitTypingMode(restoreFocus: true);
            }
        };

        _appState.PropertyChanged += OnAppStatePropertyChanged;
        _appState.VoiceMeter.PropertyChanged += OnVoiceMeterPropertyChanged;
        _guide.StateChanged += OnGuideStateChanged;

        // Pre-warm HWND for 0 ms reveal and sync initial visibility (Ready bar shows immediately if AlwaysShowCommandBar)
        PositionOnPrimaryTopCenter();
        WpfHelpers.EnsureWindowHandle(this);
        SyncOnUiThread();
    }

    // MARK: - Public API

    public void SyncNow()
    {
        if (_disposed || Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished) return;
        if (Dispatcher.CheckAccess())
            SyncOnUiThread();
        else
            Dispatcher.BeginInvoke(new Action(SyncOnUiThread));
    }

    public void EnterTypingMode()
    {
        RunOnUi(() =>
        {
            if (_disposed) return;
            if (_appState.PendingConfirmation is not null) return;

            if (_isTypingMode)
            {
                if (!IsVisible) Show();
                WpfHelpers.SetStealthExcludeFromCapture(this, exclude: true);
                Topmost = true;
                Activate();
                _inputBox.Focus();
                WpfInput.Keyboard.Focus(_inputBox);
                return;
            }

            // Capture the user's active window BEFORE taking focus so we can restore it on submit/Esc/voice.
            var ownHwnd = new WpfInterop.WindowInteropHelper(this).Handle;
            var fg = WpfHelpers.GetForegroundWindow();
            if (fg != IntPtr.Zero && fg != ownHwnd)
                _previousHwnd = fg;

            _hideDebounceTimer.Stop();
            _isTypingMode = true;

            bool steering = _hasRunningTask();
            _typingNormalIcon.Visibility = steering ? Wpf.Visibility.Collapsed : Wpf.Visibility.Visible;
            _typingSteerIcon.Visibility = steering ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
            if (steering)
            {
                _inputPlaceholder.Text = "Steer Benson...";
            }
            else
            {
                _inputPlaceholder.Text = ExamplePlaceholders[_placeholderIndex % ExamplePlaceholders.Length];
                _placeholderIndex = (_placeholderIndex + 1) % ExamplePlaceholders.Length;
            }

            _inputBox.Text = string.Empty;
            _historyIndex = null;
            _draftBeforeHistory = string.Empty;
            UpdateInputAffordances();

            Focusable = true;
            WpfHelpers.ApplyOverlayWindowStyles(this, clickThrough: false, noActivate: false);
            WpfHelpers.SetStealthExcludeFromCapture(this, exclude: true);

            _suppressDeactivate = true;
            try
            {
                SyncOnUiThread();
                if (!IsVisible)
                    Show();
                WpfHelpers.SetStealthExcludeFromCapture(this, exclude: true);
                Topmost = true;
                Activate();
                _inputBox.Focus();
                WpfInput.Keyboard.Focus(_inputBox);
            }
            finally
            {
                Dispatcher.BeginInvoke(WpfThreading.DispatcherPriority.Input, new Action(() =>
                {
                    _suppressDeactivate = false;
                    if (!_disposed && _isTypingMode && IsVisible)
                    {
                        _inputBox.Focus();
                        WpfInput.Keyboard.Focus(_inputBox);
                    }
                }));
            }

            _onTypingShownCue?.Invoke();
        });
    }

    public void ExitTypingMode(bool restoreFocus)
    {
        RunOnUi(() =>
        {
            if (_disposed) return;
            if (!_isTypingMode)
            {
                if (restoreFocus && _previousHwnd != IntPtr.Zero)
                {
                    var target = _previousHwnd;
                    _previousHwnd = IntPtr.Zero;
                    WpfHelpers.SetForegroundWindow(target);
                }
                return;
            }

            var prev = _previousHwnd;
            _previousHwnd = IntPtr.Zero;

            _isTypingMode = false;
            _inputBox.Text = string.Empty;
            _historyIndex = null;
            _draftBeforeHistory = string.Empty;
            UpdateInputAffordances();

            _suppressDeactivate = true;
            try
            {
                WpfInput.Keyboard.ClearFocus();
                Focusable = false;
                WpfHelpers.ApplyOverlayWindowStyles(this, clickThrough: false, noActivate: true);
                WpfHelpers.SetStealthExcludeFromCapture(this, _appState.StealthOnScreenShare);

                if (!IsActiveState())
                {
                    _hideDebounceTimer.Stop();
                    if (IsVisible) Hide();
                }
                else
                {
                    SyncOnUiThread();
                }
            }
            finally
            {
                _suppressDeactivate = false;
            }

            if (restoreFocus && prev != IntPtr.Zero)
            {
                WpfHelpers.SetForegroundWindow(prev);
            }
        });
    }

    public void ToggleTypingMode()
    {
        RunOnUi(() =>
        {
            if (_disposed) return;
            if (_isTypingMode) ExitTypingMode(restoreFocus: true);
            else EnterTypingMode();
        });
    }

    public void RecordCommandHistory(string cmd)
    {
        var trimmed = (cmd ?? string.Empty).Trim();
        if (trimmed.Length == 0 || PrivacyRedactor.ContainsSecret(trimmed)) return;
        RunOnUi(() =>
        {
            if (_history.Count == 0 || !string.Equals(_history[^1], trimmed, StringComparison.Ordinal))
            {
                _history.Add(trimmed);
                if (_history.Count > MaxHistoryCount)
                    _history.RemoveRange(0, _history.Count - MaxHistoryCount);
            }
        });
    }

    public void HideImmediately()
    {
        if (_disposed || Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished) return;
        void DoHide()
        {
            _hideDebounceTimer.Stop();
            _dodgeDepth = 0;
            _isTypingMode = false;
            _isOpenMicVisual = false;
            _previousHwnd = IntPtr.Zero;
            _lastConfirmation = null;
            Focusable = false;
            WpfHelpers.ApplyOverlayWindowStyles(this, clickThrough: false, noActivate: true);
            if (IsVisible) Hide();
        }
        if (Dispatcher.CheckAccess()) DoHide();
        else Dispatcher.BeginInvoke(new Action(DoHide));
    }

    protected override void OnDpiChanged(Wpf.DpiScale oldDpi, Wpf.DpiScale newDpi)
    {
        base.OnDpiChanged(oldDpi, newDpi);
        if (!_disposed)
            WpfHelpers.SetStealthExcludeFromCapture(this, _isTypingMode || _appState.StealthOnScreenShare);
    }

    public async Task<T> WithTemporaryDodgeAsync<T>(PointD globalPoint, Func<Task<T>> action)
    {
        if (_disposed)
            return await action().ConfigureAwait(false);

        if (Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished)
        {
            if (_appState.PendingConfirmation is not null)
                throw new InvalidOperationException("Blocked click on active confirmation dialog");
            return await action().ConfigureAwait(false);
        }

        (bool blocked, bool dodged) = await Dispatcher.InvokeAsync(() =>
        {
            if (_disposed)
                return (false, false);

            // Never dodge while the user is actively typing or steering inline.
            if (_isTypingMode)
                return (false, false);

            double scale = WpfHelpers.GetDpiScale(this);
            if (_appState.PendingConfirmation is not null)
            {
                double confirmPad = Math.Max(12.0, 12.0 * scale);
                if (IsVisible)
                {
                    var confirmFrame = WpfHelpers.GetWindowPhysicalBounds(this);
                    if (confirmFrame.InsetBy(-confirmPad, -confirmPad).Contains(globalPoint))
                        return (true, false);
                }
                else if (_dodgeDepth > 0 && _dodgedFrame.InsetBy(-confirmPad, -confirmPad).Contains(globalPoint))
                {
                    return (true, false);
                }
                return (false, false);
            }

            if (!IsVisible && _dodgeDepth == 0)
                return (false, false);

            var frame = _dodgeDepth > 0 ? _dodgedFrame : WpfHelpers.GetWindowPhysicalBounds(this);
            double pad = 36.0 * scale;
            if (!frame.InsetBy(-pad, -pad).Contains(globalPoint))
                return (false, false);

            if (_dodgeDepth == 0)
            {
                _dodgedFrame = frame;
                WpfHelpers.ApplyOverlayWindowStyles(this, clickThrough: true, noActivate: true);
                Hide();
            }
            _dodgeDepth++;
            return (false, true);
        });

        if (blocked)
            throw new InvalidOperationException("Blocked click on active confirmation dialog");

        if (!dodged)
            return await action().ConfigureAwait(false);

        try
        {
            await Task.Delay(25).ConfigureAwait(false);
            return await action().ConfigureAwait(false);
        }
        finally
        {
            if (!_disposed && !Dispatcher.HasShutdownStarted && !Dispatcher.HasShutdownFinished)
            {
                await Dispatcher.InvokeAsync(() =>
                {
                    if (_disposed) return;
                    if (_dodgeDepth > 0) _dodgeDepth--;
                    if (_dodgeDepth == 0)
                    {
                        WpfHelpers.ApplyOverlayWindowStyles(this, clickThrough: false, noActivate: !_isTypingMode);
                        if (IsActiveState()) SyncOnUiThread();
                    }
                });
            }
        }
    }

    // MARK: - Reactive Listeners

    private void OnAppStatePropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        switch (e.PropertyName)
        {
            case nameof(AppState.Phase):
            case nameof(AppState.PendingConfirmation):
            case nameof(AppState.CanUndoLastTask):
            case nameof(AppState.LastTaskUndoSummary):
            case nameof(AppState.BackgroundPipThumbnail):
            case nameof(AppState.BackgroundPipTabTitle):
            case nameof(AppState.BackgroundPipTabId):
            case nameof(AppState.IsScreenRecording):
            case nameof(AppState.ScreenRecordingCountdown):
            case nameof(AppState.LiveStatusText):
            case nameof(AppState.ErrorPillLabel):
            case nameof(AppState.PausedByUserTakeover):
            case nameof(AppState.IsSessionAwake):
            case nameof(AppState.IsWakeListeningEnabled):
            case nameof(AppState.ListeningEnabled):
            case nameof(AppState.IsListeningPausedForLock):
            case nameof(AppState.OpenSessionDeadline):
            case nameof(AppState.OpenSessionDuration):
            case nameof(AppState.StatusPillPlacement):
            case nameof(AppState.AlwaysShowCommandBar):
            case nameof(AppState.CommandBarHotkey):
            case nameof(AppState.StealthOnScreenShare):
            case nameof(AppState.RequireVoiceConfirmation):
                SyncNow();
                break;
        }
    }

    private void OnVoiceMeterPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName != nameof(VoiceMeterState.Level)) return;
        if (_disposed || Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished) return;
        if (Dispatcher.CheckAccess()) UpdateMarkLevels();
        else Dispatcher.BeginInvoke(new Action(UpdateMarkLevels));
    }

    private void OnGuideStateChanged() => SyncNow();

    private UnifiedBarDisplayMode ResolveCurrentMode() =>
        StatusPillPolicy.ResolveUnifiedBarMode(
            phase: _appState.Phase,
            isTypingMode: _isTypingMode,
            hasRunningTask: _hasRunningTask(),
            alwaysShowCommandBar: _appState.AlwaysShowCommandBar,
            isSessionAwake: _appState.IsSessionAwake,
            isListeningEnabled: _appState.IsWakeListeningEnabled,
            isPausedForLock: _appState.IsListeningPausedForLock,
            hasPendingConfirmation: _appState.PendingConfirmation is not null,
            isScreenRecording: _appState.IsScreenRecording,
            recordingCountdown: _appState.ScreenRecordingCountdown,
            canUndoLastTask: _appState.CanUndoLastTask,
            errorPillLabel: _appState.ErrorPillLabel,
            pausedByUserTakeover: _appState.PausedByUserTakeover,
            isGuideActive: _guide.IsActive);

    private bool IsActiveState() => ResolveCurrentMode() != UnifiedBarDisplayMode.Hidden;

    // MARK: - Core Sync

    private void SyncOnUiThread()
    {
        if (_disposed) return;

        // If SafetyGate raises a confirmation while typing, exit typing cleanly so approval UI is never occluded.
        if (_isTypingMode && _appState.PendingConfirmation is not null)
        {
            _isTypingMode = false;
            _previousHwnd = IntPtr.Zero;
            _inputBox.Text = string.Empty;
            _historyIndex = null;
            _draftBeforeHistory = string.Empty;
            UpdateInputAffordances();
            _suppressDeactivate = true;
            try
            {
                WpfInput.Keyboard.ClearFocus();
                Focusable = false;
                WpfHelpers.ApplyOverlayWindowStyles(this, clickThrough: false, noActivate: true);
            }
            finally
            {
                _suppressDeactivate = false;
            }
        }

        WpfHelpers.SetStealthExcludeFromCapture(this, _isTypingMode || _appState.StealthOnScreenShare);

        var mode = ResolveCurrentMode();
        if (mode == UnifiedBarDisplayMode.Hidden)
        {
            _lastConfirmation = null;
            _isOpenMicVisual = false;
            if (IsVisible && !_hideDebounceTimer.IsEnabled)
                _hideDebounceTimer.Start();
            return;
        }

        _hideDebounceTimer.Stop();
        bool wasConfirmVisible = IsVisible && _confirmCard.Visibility == Wpf.Visibility.Visible;

        var phase = _appState.Phase;
        var pending = _appState.PendingConfirmation;
        var isRec = _appState.IsScreenRecording;
        var countdown = _appState.ScreenRecordingCountdown;
        var isRecActive = isRec || (countdown ?? 0) > 0;
        var guideActive = _guide.IsActive;
        var errorLabel = _appState.ErrorPillLabel;
        var pausedByUser = _appState.PausedByUserTakeover;

        switch (mode)
        {
            case UnifiedBarDisplayMode.Typing:
            case UnifiedBarDisplayMode.TypingSteering:
            {
                _isOpenMicVisual = false;
                _readyBar.Visibility = Wpf.Visibility.Collapsed;
                _typingBar.Visibility = Wpf.Visibility.Visible;
                _statusPill.Visibility = Wpf.Visibility.Collapsed;
                _guidePill.Visibility = Wpf.Visibility.Collapsed;
                _undoChipButton.Visibility = Wpf.Visibility.Collapsed;
                _confirmCard.Visibility = Wpf.Visibility.Collapsed;
                _pipCardButton.Visibility = Wpf.Visibility.Collapsed;

                bool steering = mode == UnifiedBarDisplayMode.TypingSteering;
                _typingNormalIcon.Visibility = steering ? Wpf.Visibility.Collapsed : Wpf.Visibility.Visible;
                _typingSteerIcon.Visibility = steering ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                if (steering)
                {
                    _inputPlaceholder.Text = "Steer Benson...";
                }
                else if (_inputPlaceholder.Text == "Steer Benson...")
                {
                    _inputPlaceholder.Text = ExamplePlaceholders[_placeholderIndex % ExamplePlaceholders.Length];
                }
                break;
            }

            case UnifiedBarDisplayMode.Ready:
            case UnifiedBarDisplayMode.ReadyOpenMic:
            {
                bool openMic = mode == UnifiedBarDisplayMode.ReadyOpenMic;
                _isOpenMicVisual = openMic;
                _readyBar.Visibility = Wpf.Visibility.Visible;
                _typingBar.Visibility = Wpf.Visibility.Collapsed;
                _statusPill.Visibility = Wpf.Visibility.Collapsed;
                _guidePill.Visibility = Wpf.Visibility.Collapsed;
                _undoChipButton.Visibility = Wpf.Visibility.Collapsed;
                _confirmCard.Visibility = Wpf.Visibility.Collapsed;
                _pipCardButton.Visibility = Wpf.Visibility.Collapsed;

                _readyBar.BorderBrush = openMic ? ReadyBorderOpenMicBrush : ReadyBorderDormantBrush;

                var hkLabel = _appState.CommandBarHotkey.DisplayName();
                bool hasHk = !string.IsNullOrWhiteSpace(hkLabel) && !hkLabel.Equals("Off", StringComparison.OrdinalIgnoreCase);
                _readyHotkeyHintBorder.Visibility = hasHk ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                if (hasHk) _readyHotkeyHintText.Text = hkLabel;

                UpdateReadyMicVisual();
                break;
            }

            case UnifiedBarDisplayMode.UndoChip:
            {
                _isOpenMicVisual = false;
                _readyBar.Visibility = Wpf.Visibility.Collapsed;
                _typingBar.Visibility = Wpf.Visibility.Collapsed;
                _statusPill.Visibility = Wpf.Visibility.Collapsed;
                _guidePill.Visibility = Wpf.Visibility.Collapsed;
                _confirmCard.Visibility = Wpf.Visibility.Collapsed;
                _pipCardButton.Visibility = Wpf.Visibility.Collapsed;
                _undoChipButton.Visibility = Wpf.Visibility.Visible;

                var summary = _appState.LastTaskUndoSummary;
                bool hasSummary = !string.IsNullOrWhiteSpace(summary);
                _undoDotText.Visibility = hasSummary ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                _undoSummaryText.Visibility = hasSummary ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                _undoSummaryText.Text = summary;
                break;
            }

            case UnifiedBarDisplayMode.Working:
            default:
            {
                _isOpenMicVisual = false;
                _readyBar.Visibility = Wpf.Visibility.Collapsed;
                _typingBar.Visibility = Wpf.Visibility.Collapsed;
                _undoChipButton.Visibility = Wpf.Visibility.Collapsed;

                bool isPausedState = !isRecActive &&
                                     pending is null &&
                                     (phase == JarvisPhase.Paused || (pausedByUser && phase is JarvisPhase.Sleeping or JarvisPhase.Acting));

                bool isErrorState = !isRecActive &&
                                    pending is null &&
                                    !isPausedState &&
                                    (phase == JarvisPhase.Error || (!string.IsNullOrWhiteSpace(errorLabel) && phase == JarvisPhase.Sleeping));

                if (pending is not null)
                {
                    // Amber inline header bar directly above the confirmation card
                    _guidePill.Visibility = Wpf.Visibility.Collapsed;
                    _statusPill.Visibility = Wpf.Visibility.Visible;
                    _confirmCard.Visibility = Wpf.Visibility.Visible;
                    _pipCardButton.Visibility = Wpf.Visibility.Collapsed;

                    ShowWorkingMark(JarvisPhase.Confirming);

                    _recDot.Visibility = Wpf.Visibility.Collapsed;
                    _statusText.Text = "Waiting for you";
                    _statusText.Foreground = WpfHelpers.WhiteBrush;
                    _statusPill.BorderBrush = WorkingBorderAmberBrush;
                    _statusClickArea.Cursor = WpfInput.Cursors.Arrow;
                    _statusClickArea.ToolTip = null;
                    _resumeButton.Visibility = Wpf.Visibility.Collapsed;
                    _stopButton.Visibility = Wpf.Visibility.Visible;
                    _stopButton.ToolTip = "Cancel action and stop Benson";
                    _dismissErrorButton.Visibility = Wpf.Visibility.Collapsed;

                    var copy = ConfirmCopy.For(pending);
                    _confirmTitle.Text = copy.Title;
                    _confirmMessage.Text = copy.Message;
                    _confirmMessage.Visibility = copy.Message.Length > 0 ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                    _confirmDetail.Text = copy.Detail;
                    _confirmDetail.FontFamily = copy.DetailIsCode ? WpfHelpers.MonoFont : WpfHelpers.UiFont;
                    _confirmDetail.FontSize = copy.DetailIsCode ? 12 : 13;
                    _confirmDetailBox.Visibility = copy.Detail.Length > 0 ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                    _confirmVoiceHint.Visibility = _appState.RequireVoiceConfirmation ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                }
                else if (guideActive && phase == JarvisPhase.Sleeping && !isRecActive && !isPausedState && !isErrorState)
                {
                    _confirmCard.Visibility = Wpf.Visibility.Collapsed;
                    _statusPill.Visibility = Wpf.Visibility.Collapsed;
                    _guidePill.Visibility = Wpf.Visibility.Visible;
                    _guideStepText.Text = $"Step {_guide.StepProgressLabel}";
                    UpdatePipCard(allowShow: true);
                }
                else
                {
                    _confirmCard.Visibility = Wpf.Visibility.Collapsed;
                    _guidePill.Visibility = Wpf.Visibility.Collapsed;
                    _statusPill.Visibility = Wpf.Visibility.Visible;

                    ShowWorkingMark(phase, isRecActive, isErrorState, isPausedState);

                    _recDot.Visibility = isRecActive ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                    _statusText.Text = ResolveStatusTitle(phase, isRec, countdown, guideActive, errorLabel, pausedByUser);

                    bool canSteer = !isErrorState && !isPausedState && !isRecActive &&
                                    phase is JarvisPhase.Thinking or JarvisPhase.Acting;
                    _statusClickArea.Cursor = canSteer ? WpfInput.Cursors.Hand : WpfInput.Cursors.Arrow;
                    _statusClickArea.ToolTip = canSteer ? "Click to steer Benson" : null;

                    if (isErrorState)
                    {
                        _statusPill.BorderBrush = WorkingBorderErrorBrush;
                        _statusText.Foreground = ErrorTextBrush;
                        _resumeButton.Visibility = Wpf.Visibility.Collapsed;
                        _stopButton.Visibility = Wpf.Visibility.Collapsed;
                        _dismissErrorButton.Visibility = Wpf.Visibility.Visible;
                    }
                    else if (isPausedState)
                    {
                        _statusPill.BorderBrush = WorkingBorderAmberBrush;
                        _statusText.Foreground = WpfHelpers.WhiteBrush;
                        _resumeButton.Visibility = _onResumeFromPause is not null ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
                        _stopButton.Visibility = Wpf.Visibility.Visible;
                        _stopButton.ToolTip = "Cancel paused task";
                        _dismissErrorButton.Visibility = Wpf.Visibility.Collapsed;
                    }
                    else
                    {
                        _statusPill.BorderBrush = WorkingBorderNormalBrush;
                        _statusText.Foreground = WpfHelpers.WhiteBrush;
                        _resumeButton.Visibility = Wpf.Visibility.Collapsed;
                        _stopButton.Visibility = Wpf.Visibility.Visible;
                        _stopButton.ToolTip = isRecActive ? "Stop screen recording" : "Stop Benson immediately";
                        _dismissErrorButton.Visibility = Wpf.Visibility.Collapsed;
                    }

                    UpdatePipCard(allowShow: !isErrorState);
                }
                break;
            }
        }

        PositionOnPrimaryTopCenter();

        if (!IsVisible && _dodgeDepth == 0)
        {
            Show();
            WpfHelpers.SetStealthExcludeFromCapture(this, _isTypingMode || _appState.StealthOnScreenShare);
            Topmost = true;
        }

        bool isConfirmVisible = IsVisible && _confirmCard.Visibility == Wpf.Visibility.Visible && pending is not null;
        if (isConfirmVisible)
        {
            if (!wasConfirmVisible || !ReferenceEquals(pending, _lastConfirmation))
            {
                _lastConfirmation = pending;
                _confirmShownAtUtc = DateTime.UtcNow;
            }
        }
        else if (pending is null)
        {
            _lastConfirmation = null;
        }
    }

    private void UpdatePipCard(bool allowShow)
    {
        var pipBytes = _appState.BackgroundPipThumbnail;
        if (allowShow && pipBytes is { Length: > 0 })
        {
            if (!ReferenceEquals(pipBytes, _lastPipBytes))
            {
                _lastPipBytes = pipBytes;
                _pipImage.Source = WpfHelpers.DecodeImageFromBytes(pipBytes);
            }
            var title = _appState.BackgroundPipTabTitle;
            _pipTitleText.Text = string.IsNullOrWhiteSpace(title) ? "Background Tab" : title;
            _activePipTabId = _appState.BackgroundPipTabId;
            _pipCardButton.Visibility = _pipImage.Source is not null ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
        }
        else
        {
            _pipCardButton.Visibility = Wpf.Visibility.Collapsed;
        }
    }

    private void UpdateReadyMicVisual()
    {
        bool listeningOff = !_isOpenMicVisual && (!_appState.IsWakeListeningEnabled || _appState.IsListeningPausedForLock);
        _readyMark.Show(
            listeningOff ? BensonMark.Palette.Gray : BensonMark.Palette.Blue,
            _isOpenMicVisual ? BensonMark.Motion.Voice : BensonMark.Motion.Still);
        _readyMark.Opacity = _isOpenMicVisual || _isMicHovered ? 1.0 : 0.92;
        _readyMicButton.ToolTip = _isOpenMicVisual ? "Listening for follow-ups. Click to stop"
            : !listeningOff ? "Click to speak to Benson"
            : _appState.IsListeningPausedForLock ? "Listening paused while locked. Click to listen"
            : "Voice listening is off. Click to listen";
    }

    private void UpdateMarkLevels()
    {
        if (_disposed) return;
        _readyMark.SetLevel(_appState.VoiceMeter.Level);
        _workingMark.SetLevel(_appState.VoiceMeter.Level);
    }

    private void ShowWorkingMark(JarvisPhase phase, bool isRecording = false, bool isError = false, bool isPaused = false)
    {
        var (palette, motion) = BensonMark.Look(phase, isRecording, isError, isPaused);
        _workingMark.Show(palette, motion);
        _workingMark.Opacity = isPaused ? 0.75 : 1.0;
    }

    private string ResolveStatusTitle(
        JarvisPhase phase,
        bool isRec,
        int? countdown,
        bool guideActive,
        string? errorLabel,
        bool pausedByUser) =>
        StatusPillPolicy.ResolvedStatusTitle(
            phase,
            _appState.LiveStatusText,
            isRec,
            countdown,
            guideActive,
            _guide.StepProgressLabel,
            liveStatusTarget: string.Empty,
            errorLabel: errorLabel,
            pausedByUserTakeover: pausedByUser);

    private void PositionOnPrimaryTopCenter()
    {
        double targetWidth = _isTypingMode ? TypingWindowWidth : PillWindowWidth;
        if (Math.Abs(Width - targetWidth) > 0.5)
            Width = targetWidth;

        var primary = WpfHelpers.GetPrimaryScreenDipBounds();
        var placement = StatusPillPolicy.ParsePlacement(_appState.StatusPillPlacement);
        double targetLeft = StatusPillPolicy.PanelOriginX(placement, primary, targetWidth, margin: 8.0);
        double targetTop = primary.Y + 6.0;
        if (Math.Abs(Left - targetLeft) > 0.5) Left = targetLeft;
        if (Math.Abs(Top - targetTop) > 0.5) Top = targetTop;
    }

    // MARK: - Inline Typing & History Handlers

    private void UpdateInputAffordances()
    {
        bool empty = string.IsNullOrWhiteSpace(_inputBox.Text);
        _inputPlaceholder.Visibility = _inputBox.Text.Length == 0 ? Wpf.Visibility.Visible : Wpf.Visibility.Collapsed;
        _sendButton.IsEnabled = !empty;
        _sendButton.Background = empty ? SendDisabledBrush : WpfHelpers.WhiteBrush;
    }

    private void OnInputPreviewKeyDown(object sender, WpfInput.KeyEventArgs e)
    {
        switch (e.Key)
        {
            case WpfInput.Key.Enter:
                e.Handled = true;
                SubmitCurrentInput();
                break;
            case WpfInput.Key.Escape:
                e.Handled = true;
                ExitTypingMode(restoreFocus: true);
                break;
            case WpfInput.Key.Up:
                e.Handled = true;
                NavigateHistoryUp();
                break;
            case WpfInput.Key.Down:
                e.Handled = true;
                NavigateHistoryDown();
                break;
        }
    }

    private void NavigateHistoryUp()
    {
        if (_history.Count == 0) return;
        if (_historyIndex is { } idx)
        {
            int next = Math.Max(0, idx - 1);
            _historyIndex = next;
            SetInputWithCaret(_history[next]);
        }
        else
        {
            _draftBeforeHistory = _inputBox.Text;
            int last = _history.Count - 1;
            _historyIndex = last;
            SetInputWithCaret(_history[last]);
        }
    }

    private void NavigateHistoryDown()
    {
        if (_historyIndex is not { } idx) return;
        if (idx + 1 < _history.Count)
        {
            int next = idx + 1;
            _historyIndex = next;
            SetInputWithCaret(_history[next]);
        }
        else
        {
            _historyIndex = null;
            SetInputWithCaret(_draftBeforeHistory);
        }
    }

    private void SetInputWithCaret(string text)
    {
        _inputBox.Text = text;
        _inputBox.CaretIndex = text.Length;
    }

    private void SubmitCurrentInput()
    {
        var cmd = (_inputBox.Text ?? string.Empty).Trim();
        var prev = _previousHwnd;
        bool steering = _hasRunningTask();
        ExitTypingMode(restoreFocus: false);

        if (cmd.Length == 0)
        {
            if (prev != IntPtr.Zero) WpfHelpers.SetForegroundWindow(prev);
            return;
        }

        RecordCommandHistory(cmd);
        if (prev != IntPtr.Zero) WpfHelpers.SetForegroundWindow(prev);

        if (steering)
        {
            _onSteerCommand?.Invoke(cmd);
        }
        else
        {
            var timer = new WpfThreading.DispatcherTimer(WpfThreading.DispatcherPriority.Normal, Dispatcher)
            {
                Interval = TimeSpan.FromMilliseconds(90)
            };
            timer.Tick += (_, _) =>
            {
                timer.Stop();
                if (!_disposed) _onSubmitCommand?.Invoke(cmd);
            };
            timer.Start();
        }
    }

    private void SwitchTypingToVoice()
    {
        var prev = _previousHwnd;
        ExitTypingMode(restoreFocus: false);
        if (prev != IntPtr.Zero) WpfHelpers.SetForegroundWindow(prev);
        _onVoiceTap?.Invoke();
    }

    // MARK: - Subtree Builders

    private static WpfControls.Canvas BuildMicGlyph(WpfMedia.Brush brush)
    {
        var canvas = new WpfControls.Canvas
        {
            Width = 12,
            Height = 12,
            HorizontalAlignment = Wpf.HorizontalAlignment.Center,
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            IsHitTestVisible = false
        };

        canvas.Children.Add(new WpfShapes.Path
        {
            Data = MicCapsuleGeometry,
            Fill = brush
        });
        canvas.Children.Add(new WpfShapes.Path
        {
            Data = MicCradleGeometry,
            Stroke = brush,
            StrokeThickness = 1.2,
            StrokeStartLineCap = WpfMedia.PenLineCap.Round,
            StrokeEndLineCap = WpfMedia.PenLineCap.Round
        });
        return canvas;
    }

    private (
        WpfControls.Border Bar,
        WpfControls.Border MicBtn,
        WpfControls.TextBlock PromptText,
        WpfControls.Border HotkeyHintBorder,
        WpfControls.TextBlock HotkeyHintText) BuildReadyBar()
    {
        var grid = new WpfControls.Grid
        {
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };
        grid.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = Wpf.GridLength.Auto });
        grid.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = new Wpf.GridLength(1, Wpf.GridUnitType.Star) });

        // Left: Benson's mark, which is also the microphone button (non-focus-stealing)
        var micBtn = new WpfControls.Border
        {
            Background = WpfHelpers.TransparentBrush,
            Cursor = WpfInput.Cursors.Hand,
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            Margin = new Wpf.Thickness(0, 0, 9, 0),
            Child = _readyMark
        };
        micBtn.MouseEnter += (_, _) =>
        {
            _isMicHovered = true;
            UpdateReadyMicVisual();
        };
        micBtn.MouseLeave += (_, _) =>
        {
            _isMicHovered = false;
            UpdateReadyMicVisual();
        };
        micBtn.MouseLeftButtonDown += (_, e) => e.Handled = true;
        micBtn.MouseLeftButtonUp += (_, e) =>
        {
            e.Handled = true;
            if (_disposed) return;
            if (_isOpenMicVisual)
                _onEndOpenSession?.Invoke();
            else
                _onVoiceTap?.Invoke();
        };
        WpfControls.Grid.SetColumn(micBtn, 0);

        // Middle + Right: Clickable "Ask Benson..." prompt + compact keycap hint capsule
        var promptGrid = new WpfControls.Grid
        {
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };
        promptGrid.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = new Wpf.GridLength(1, Wpf.GridUnitType.Star) });
        promptGrid.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = Wpf.GridLength.Auto });

        var promptText = new WpfControls.TextBlock
        {
            Text = "Ask Benson...",
            FontFamily = WpfHelpers.UiFont,
            FontSize = 12.5,
            FontWeight = Wpf.FontWeights.Medium,
            Foreground = ReadyPromptIdleBrush,
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            TextTrimming = Wpf.TextTrimming.CharacterEllipsis
        };
        WpfControls.Grid.SetColumn(promptText, 0);

        var hkText = new WpfControls.TextBlock
        {
            Text = _appState.CommandBarHotkey.DisplayName(),
            FontFamily = WpfHelpers.UiFont,
            FontSize = 10,
            FontWeight = Wpf.FontWeights.Medium,
            Foreground = WpfHelpers.HexBrush("#6BFFFFFF"),
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };
        var hkBorder = WpfHelpers.MakeRoundedBorder(
            child: hkText,
            cornerRadius: 8,
            background: WpfHelpers.HexBrush("#14FFFFFF"),
            padding: new Wpf.Thickness(6, 2, 6, 2));
        hkBorder.VerticalAlignment = Wpf.VerticalAlignment.Center;
        hkBorder.Margin = new Wpf.Thickness(8, 0, 0, 0);
        WpfControls.Grid.SetColumn(hkBorder, 1);

        promptGrid.Children.Add(promptText);
        promptGrid.Children.Add(hkBorder);

        var promptHit = new WpfControls.Border
        {
            Background = WpfHelpers.TransparentBrush,
            Cursor = WpfInput.Cursors.Hand,
            VerticalAlignment = Wpf.VerticalAlignment.Stretch,
            Child = promptGrid
        };
        promptHit.MouseEnter += (_, _) => promptText.Foreground = ReadyPromptHoverBrush;
        promptHit.MouseLeave += (_, _) => promptText.Foreground = ReadyPromptIdleBrush;
        promptHit.MouseLeftButtonDown += (_, e) => e.Handled = true;
        promptHit.MouseLeftButtonUp += (_, e) =>
        {
            e.Handled = true;
            if (!_disposed) EnterTypingMode();
        };
        WpfControls.Grid.SetColumn(promptHit, 1);

        grid.Children.Add(micBtn);
        grid.Children.Add(promptHit);

        var bar = WpfHelpers.MakeRoundedBorder(
            child: grid,
            cornerRadius: 18,
            background: WpfHelpers.BlackBrush,
            borderBrush: ReadyBorderDormantBrush,
            borderThickness: 0.9,
            padding: new Wpf.Thickness(MarkInset, 0, 8, 0),
            effect: WpfHelpers.MakeShadow(blurRadius: 14, shadowDepth: 4, opacity: 0.34));
        bar.Width = ReadyBarWidth;
        bar.Height = CompactBarHeight;
        bar.HorizontalAlignment = Wpf.HorizontalAlignment.Center;
        bar.Visibility = Wpf.Visibility.Collapsed;

        return (bar, micBtn, promptText, hkBorder, hkText);
    }

    private (
        WpfControls.Border Bar,
        WpfShapes.Path NormalIcon,
        WpfShapes.Path SteerIcon,
        WpfControls.TextBox InputBox,
        WpfControls.TextBlock Placeholder,
        WpfControls.Button SendButton) BuildTypingBar()
    {
        var row = new WpfControls.Grid
        {
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };
        row.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = Wpf.GridLength.Auto });
        row.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = new Wpf.GridLength(1, Wpf.GridUnitType.Star) });
        row.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = Wpf.GridLength.Auto });
        row.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = Wpf.GridLength.Auto });

        // Normal waveform icon (blue)
        var waveGeom = new WpfMedia.GeometryGroup();
        double[] xs = [1.5, 4.5, 7.5, 10.5, 13.5];
        double[] hs = [4.0, 9.0, 13.0, 8.0, 4.5];
        for (int i = 0; i < xs.Length; i++)
        {
            waveGeom.Children.Add(new WpfMedia.RectangleGeometry(new Wpf.Rect(xs[i] - 0.85, (15.0 - hs[i]) * 0.5, 1.7, hs[i]), 0.85, 0.85));
        }
        WpfHelpers.Freeze(waveGeom);
        var normalIcon = new WpfShapes.Path
        {
            Data = waveGeom,
            Width = 15,
            Height = 15,
            Fill = WpfHelpers.HexBrush("#FF59C7FF"),
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };

        // Steering turn-right icon (green)
        var steerFig = new WpfMedia.PathFigure { StartPoint = new Wpf.Point(3, 12), IsClosed = false };
        steerFig.Segments.Add(new WpfMedia.LineSegment(new Wpf.Point(3, 6.5), true));
        steerFig.Segments.Add(new WpfMedia.LineSegment(new Wpf.Point(12.5, 6.5), true));
        var steerHead = new WpfMedia.PathFigure { StartPoint = new Wpf.Point(9, 3), IsClosed = false };
        steerHead.Segments.Add(new WpfMedia.LineSegment(new Wpf.Point(12.5, 6.5), true));
        steerHead.Segments.Add(new WpfMedia.LineSegment(new Wpf.Point(9, 10), true));
        var steerIcon = new WpfShapes.Path
        {
            Data = WpfHelpers.Freeze(new WpfMedia.PathGeometry([steerFig, steerHead])),
            Width = 15,
            Height = 15,
            Stroke = WpfHelpers.HexBrush("#FF5CE08A"),
            StrokeThickness = 2.0,
            StrokeStartLineCap = WpfMedia.PenLineCap.Round,
            StrokeEndLineCap = WpfMedia.PenLineCap.Round,
            StrokeLineJoin = WpfMedia.PenLineJoin.Round,
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            Visibility = Wpf.Visibility.Collapsed
        };

        var iconHost = new WpfControls.Grid
        {
            Width = 16,
            Height = 16,
            Margin = new Wpf.Thickness(0, 0, 10, 0),
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };
        iconHost.Children.Add(normalIcon);
        iconHost.Children.Add(steerIcon);
        WpfControls.Grid.SetColumn(iconHost, 0);

        // Input box + placeholder
        var inputGrid = new WpfControls.Grid
        {
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            Margin = new Wpf.Thickness(0, 0, 8, 0)
        };
        var inputBox = new WpfControls.TextBox
        {
            FontFamily = WpfHelpers.UiFont,
            FontSize = 14,
            FontWeight = Wpf.FontWeights.Medium,
            Foreground = WpfHelpers.WhiteBrush,
            CaretBrush = WpfHelpers.WhiteBrush,
            SelectionBrush = WpfHelpers.AccentBlueBrush,
            Background = WpfHelpers.TransparentBrush,
            BorderThickness = new Wpf.Thickness(0),
            VerticalContentAlignment = Wpf.VerticalAlignment.Center,
            Padding = new Wpf.Thickness(0)
        };
        var placeholder = new WpfControls.TextBlock
        {
            Text = ExamplePlaceholders[0],
            FontFamily = WpfHelpers.UiFont,
            FontSize = 14,
            FontWeight = Wpf.FontWeights.Medium,
            Foreground = WpfHelpers.HexBrush("#6EFFFFFF"),
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            Margin = new Wpf.Thickness(2, 0, 0, 0),
            TextTrimming = Wpf.TextTrimming.CharacterEllipsis,
            IsHitTestVisible = false
        };
        inputBox.TextChanged += (_, _) => UpdateInputAffordances();
        inputBox.PreviewKeyDown += OnInputPreviewKeyDown;
        inputGrid.Children.Add(inputBox);
        inputGrid.Children.Add(placeholder);
        WpfControls.Grid.SetColumn(inputGrid, 1);

        // Voice handoff mic button
        var micBtn = WpfHelpers.MakeModernButton(
            content: BuildMicGlyph(WpfHelpers.HexBrush("#B0FFFFFF")),
            onClick: SwitchTypingToVoice,
            cornerRadius: 13,
            padding: new Wpf.Thickness(0),
            background: WpfHelpers.HexBrush("#16FFFFFF"),
            hoverBackground: WpfHelpers.HexBrush("#2BFFFFFF"),
            borderBrush: WpfHelpers.TransparentBrush,
            borderThickness: 0,
            toolTip: "Switch to voice listening",
            focusable: false);
        micBtn.Width = 26;
        micBtn.Height = 26;
        micBtn.Margin = new Wpf.Thickness(0, 0, 7, 0);
        WpfControls.Grid.SetColumn(micBtn, 2);

        // Circular send button [↑]
        var sendBtn = WpfHelpers.MakeModernButton(
            content: "\u2191",
            onClick: SubmitCurrentInput,
            cornerRadius: 13,
            padding: new Wpf.Thickness(0, 0, 0, 1),
            background: SendDisabledBrush,
            hoverBackground: WpfHelpers.WhiteBrush,
            pressedBackground: WpfHelpers.HexBrush("#D8FFFFFF"),
            foreground: WpfHelpers.BlackBrush,
            borderBrush: WpfHelpers.TransparentBrush,
            borderThickness: 0,
            fontSize: 13,
            fontWeight: Wpf.FontWeights.Bold,
            toolTip: "Send command (Enter)",
            focusable: false);
        sendBtn.Width = 26;
        sendBtn.Height = 26;
        sendBtn.IsEnabled = false;
        WpfControls.Grid.SetColumn(sendBtn, 3);

        row.Children.Add(iconHost);
        row.Children.Add(inputGrid);
        row.Children.Add(micBtn);
        row.Children.Add(sendBtn);

        var bar = WpfHelpers.MakeRoundedBorder(
            child: row,
            cornerRadius: 20,
            background: WpfHelpers.BlackBrush,
            borderBrush: WpfHelpers.HexBrush("#22FFFFFF"),
            borderThickness: 0.9,
            padding: new Wpf.Thickness(14, 0, 10, 0),
            effect: WpfHelpers.MakeShadow(blurRadius: 18, shadowDepth: 6, opacity: 0.40));
        bar.Width = TypingBarWidth;
        bar.Height = TypingBarHeight;
        bar.HorizontalAlignment = Wpf.HorizontalAlignment.Center;
        bar.Visibility = Wpf.Visibility.Collapsed;

        return (bar, normalIcon, steerIcon, inputBox, placeholder, sendBtn);
    }

    private (
        WpfControls.Border Pill,
        WpfControls.Border ClickArea,
        WpfShapes.Ellipse RecDot,
        WpfControls.TextBlock Label,
        WpfControls.Button ResumeBtn,
        WpfControls.Button StopBtn,
        WpfControls.Button DismissBtn) BuildStatusPill()
    {
        var row = new WpfControls.StackPanel
        {
            Orientation = WpfControls.Orientation.Horizontal,
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };

        var clickRow = new WpfControls.StackPanel
        {
            Orientation = WpfControls.Orientation.Horizontal,
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };

        var recDot = new WpfShapes.Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = WpfHelpers.BrushOf(WpfHelpers.RgbF(1.0, 0.30, 0.30)),
            Margin = new Wpf.Thickness(0, 0, 7, 0),
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            Visibility = Wpf.Visibility.Collapsed
        };

        var label = new WpfControls.TextBlock
        {
            Text = "Listening",
            FontFamily = WpfHelpers.UiFont,
            FontSize = 12.5,
            FontWeight = Wpf.FontWeights.SemiBold,
            Foreground = WpfHelpers.WhiteBrush,
            TextTrimming = Wpf.TextTrimming.CharacterEllipsis,
            MaxWidth = 205,
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };

        clickRow.Children.Add(recDot);
        clickRow.Children.Add(label);

        var statusClickArea = new WpfControls.Border
        {
            Background = WpfHelpers.TransparentBrush,
            Padding = new Wpf.Thickness(0, 4, 10, 4),
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            Child = clickRow
        };
        statusClickArea.MouseLeftButtonDown += (_, e) => e.Handled = true;
        statusClickArea.MouseLeftButtonUp += (_, e) =>
        {
            if (_disposed) return;
            bool isRecNow = _appState.IsScreenRecording || (_appState.ScreenRecordingCountdown ?? 0) > 0;
            bool isPausedNow = _appState.Phase == JarvisPhase.Paused || _appState.PausedByUserTakeover;
            bool isErrNow = _appState.Phase == JarvisPhase.Error || !string.IsNullOrWhiteSpace(_appState.ErrorPillLabel);
            if (!isRecNow && !isPausedNow && !isErrNow &&
                _appState.PendingConfirmation is null &&
                _appState.Phase is JarvisPhase.Thinking or JarvisPhase.Acting)
            {
                e.Handled = true;
                EnterTypingMode();
            }
        };

        var resumeBtn = WpfHelpers.MakeModernButton(
            content: "Resume",
            onClick: () => _onResumeFromPause?.Invoke(),
            cornerRadius: 10,
            padding: new Wpf.Thickness(9, 2.5, 9, 2.5),
            background: WpfHelpers.WhiteBrush,
            hoverBackground: WpfHelpers.HexBrush("#E8FFFFFF"),
            pressedBackground: WpfHelpers.HexBrush("#D0FFFFFF"),
            foreground: WpfHelpers.BlackBrush,
            borderBrush: WpfHelpers.TransparentBrush,
            borderThickness: 0,
            fontSize: 11,
            fontWeight: Wpf.FontWeights.SemiBold,
            toolTip: "Resume Benson where it left off",
            focusable: false);
        resumeBtn.Margin = new Wpf.Thickness(0, 0, 6, 0);
        resumeBtn.Visibility = Wpf.Visibility.Collapsed;

        var stopSquare = new WpfControls.Border
        {
            Width = 7,
            Height = 7,
            CornerRadius = new Wpf.CornerRadius(2),
            Background = WpfHelpers.HexBrush("#FF14171F"),
            HorizontalAlignment = Wpf.HorizontalAlignment.Center,
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };

        var stopBtn = WpfHelpers.MakeModernButton(
            content: stopSquare,
            onClick: () =>
            {
                bool rec = _appState.IsScreenRecording || (_appState.ScreenRecordingCountdown ?? 0) > 0;
                if (rec && !_hasRunningTask())
                    _onStopRecording();
                else
                    _onEmergencyStop();
            },
            cornerRadius: 9.5,
            padding: new Wpf.Thickness(0),
            background: WpfHelpers.HexBrush("#F0FFFFFF"),
            hoverBackground: WpfHelpers.WhiteBrush,
            pressedBackground: WpfHelpers.HexBrush("#D8FFFFFF"),
            borderBrush: WpfHelpers.TransparentBrush,
            borderThickness: 0,
            toolTip: "Stop Benson immediately",
            focusable: false);
        stopBtn.Width = 19;
        stopBtn.Height = 19;

        var dismissBtn = WpfHelpers.MakeModernButton(
            content: "\u00D7",
            onClick: () => _appState.DismissErrorPill(),
            cornerRadius: 9.5,
            padding: new Wpf.Thickness(0, 0, 0, 1),
            background: WpfHelpers.HexBrush("#28FFFFFF"),
            hoverBackground: WpfHelpers.HexBrush("#42FFFFFF"),
            pressedBackground: WpfHelpers.HexBrush("#58FFFFFF"),
            foreground: WpfHelpers.WhiteBrush,
            borderBrush: WpfHelpers.TransparentBrush,
            borderThickness: 0,
            fontSize: 12.5,
            fontWeight: Wpf.FontWeights.Bold,
            toolTip: "Dismiss error",
            focusable: false);
        dismissBtn.Width = 19;
        dismissBtn.Height = 19;
        dismissBtn.Visibility = Wpf.Visibility.Collapsed;

        _workingMark.Margin = new Wpf.Thickness(0, 0, 9, 0);
        row.Children.Add(_workingMark);
        row.Children.Add(statusClickArea);
        row.Children.Add(resumeBtn);
        row.Children.Add(stopBtn);
        row.Children.Add(dismissBtn);

        var pill = WpfHelpers.MakeRoundedBorder(
            child: row,
            cornerRadius: 18,
            background: WpfHelpers.BlackBrush,
            borderBrush: WorkingBorderNormalBrush,
            borderThickness: 0.9,
            padding: new Wpf.Thickness(MarkInset, 0, 8, 0),
            effect: WpfHelpers.MakeShadow(blurRadius: 14, shadowDepth: 4, opacity: 0.34));
        pill.Height = CompactBarHeight;
        pill.HorizontalAlignment = Wpf.HorizontalAlignment.Center;
        pill.MaxWidth = 340;
        pill.Visibility = Wpf.Visibility.Collapsed;
        return (pill, statusClickArea, recDot, label, resumeBtn, stopBtn, dismissBtn);
    }

    private (WpfControls.Border, WpfControls.TextBlock) BuildGuidePill()
    {
        var row = new WpfControls.StackPanel
        {
            Orientation = WpfControls.Orientation.Horizontal,
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };

        var stepText = new WpfControls.TextBlock
        {
            Text = "Step 1/1",
            FontFamily = WpfHelpers.UiFont,
            FontSize = 12.5,
            FontWeight = Wpf.FontWeights.SemiBold,
            Foreground = WpfHelpers.HexBrush("#FF63B3FF"),
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            Margin = new Wpf.Thickness(0, 0, 8, 0)
        };

        var nextBtn = WpfHelpers.MakeModernButton(
            content: "Next",
            onClick: () => _guide.AdvanceStep(),
            cornerRadius: 11,
            padding: new Wpf.Thickness(10, 3, 10, 3),
            background: WpfHelpers.WhiteBrush,
            hoverBackground: WpfHelpers.HexBrush("#E8FFFFFF"),
            pressedBackground: WpfHelpers.HexBrush("#D0FFFFFF"),
            foreground: WpfHelpers.BlackBrush,
            borderBrush: WpfHelpers.TransparentBrush,
            fontSize: 11.5,
            focusable: false);
        nextBtn.Margin = new Wpf.Thickness(0, 0, 6, 0);

        var doneBtn = WpfHelpers.MakeModernButton(
            content: "Done",
            onClick: () => _guide.Stop(completed: false),
            cornerRadius: 11,
            padding: new Wpf.Thickness(10, 3, 10, 3),
            background: WpfHelpers.HexBrush("#24FFFFFF"),
            hoverBackground: WpfHelpers.HexBrush("#38FFFFFF"),
            foreground: WpfHelpers.HexBrush("#DCFFFFFF"),
            borderBrush: WpfHelpers.TransparentBrush,
            fontSize: 11.5,
            focusable: false);

        row.Children.Add(stepText);
        row.Children.Add(nextBtn);
        row.Children.Add(doneBtn);

        var pill = WpfHelpers.MakeRoundedBorder(
            child: row,
            cornerRadius: 18,
            background: WpfHelpers.BlackBrush,
            borderBrush: WorkingBorderNormalBrush,
            borderThickness: 0.9,
            padding: new Wpf.Thickness(12, 0, 8, 0),
            effect: WpfHelpers.MakeShadow(blurRadius: 14, shadowDepth: 4, opacity: 0.34));
        pill.Height = CompactBarHeight;
        pill.HorizontalAlignment = Wpf.HorizontalAlignment.Center;
        pill.Visibility = Wpf.Visibility.Collapsed;
        return (pill, stepText);
    }

    private (WpfControls.Button, WpfControls.TextBlock, WpfControls.TextBlock) BuildUndoChip()
    {
        var row = new WpfControls.StackPanel
        {
            Orientation = WpfControls.Orientation.Horizontal,
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };
        row.Children.Add(new WpfControls.TextBlock
        {
            Text = "\u21A9 Undo",
            FontFamily = WpfHelpers.UiFont,
            FontSize = 12.5,
            FontWeight = Wpf.FontWeights.SemiBold,
            Foreground = WpfHelpers.WhiteBrush
        });
        var dot = new WpfControls.TextBlock
        {
            Text = "\u00B7",
            FontFamily = WpfHelpers.UiFont,
            FontSize = 12.5,
            Foreground = WpfHelpers.HexBrush("#73FFFFFF"),
            Margin = new Wpf.Thickness(6, 0, 6, 0)
        };
        var summary = new WpfControls.TextBlock
        {
            FontFamily = WpfHelpers.UiFont,
            FontSize = 11.5,
            FontWeight = Wpf.FontWeights.Medium,
            Foreground = WpfHelpers.HexBrush("#B8FFFFFF"),
            TextTrimming = Wpf.TextTrimming.CharacterEllipsis,
            MaxWidth = 180
        };
        row.Children.Add(dot);
        row.Children.Add(summary);

        var btn = WpfHelpers.MakeModernButton(
            content: row,
            onClick: () => _onUndoLastTask(),
            cornerRadius: 18,
            padding: new Wpf.Thickness(13, 0, 13, 0),
            background: WpfHelpers.BlackBrush,
            hoverBackground: WpfHelpers.HexBrush("#FF1A1D24"),
            pressedBackground: WpfHelpers.HexBrush("#FF262A34"),
            borderBrush: WorkingBorderNormalBrush,
            borderThickness: 0.9,
            toolTip: "Rewind Benson's last reversible actions",
            focusable: false);
        btn.Height = CompactBarHeight;
        btn.HorizontalAlignment = Wpf.HorizontalAlignment.Center;
        btn.MaxWidth = 290;
        btn.Effect = WpfHelpers.MakeShadow(blurRadius: 12, shadowDepth: 4, opacity: 0.34);
        btn.Visibility = Wpf.Visibility.Collapsed;
        return (btn, dot, summary);
    }

    private (WpfControls.Button, WpfControls.TextBlock, WpfControls.Image) BuildPipCard()
    {
        var inner = new WpfControls.StackPanel
        {
            Orientation = WpfControls.Orientation.Vertical,
            Width = 192
        };

        var headerGrid = new WpfControls.Grid
        {
            Background = WpfHelpers.BlackBrush
        };
        headerGrid.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = Wpf.GridLength.Auto });
        headerGrid.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = new Wpf.GridLength(1, Wpf.GridUnitType.Star) });
        headerGrid.ColumnDefinitions.Add(new WpfControls.ColumnDefinition { Width = Wpf.GridLength.Auto });

        var dot = new WpfShapes.Ellipse
        {
            Width = 6,
            Height = 6,
            Fill = WpfHelpers.HexBrush("#FF5CE08A"),
            Margin = new Wpf.Thickness(8, 0, 5, 0),
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };
        var title = new WpfControls.TextBlock
        {
            Text = "Background Tab",
            FontFamily = WpfHelpers.UiFont,
            FontSize = 10.5,
            FontWeight = Wpf.FontWeights.SemiBold,
            Foreground = WpfHelpers.HexBrush("#E0FFFFFF"),
            TextTrimming = Wpf.TextTrimming.CharacterEllipsis,
            VerticalAlignment = Wpf.VerticalAlignment.Center,
            Margin = new Wpf.Thickness(0, 4, 4, 4)
        };
        var arrow = new WpfControls.TextBlock
        {
            Text = "\u2197",
            FontFamily = WpfHelpers.UiFont,
            FontSize = 10,
            FontWeight = Wpf.FontWeights.Bold,
            Foreground = WpfHelpers.HexBrush("#99FFFFFF"),
            Margin = new Wpf.Thickness(0, 0, 8, 0),
            VerticalAlignment = Wpf.VerticalAlignment.Center
        };
        WpfControls.Grid.SetColumn(dot, 0);
        WpfControls.Grid.SetColumn(title, 1);
        WpfControls.Grid.SetColumn(arrow, 2);
        headerGrid.Children.Add(dot);
        headerGrid.Children.Add(title);
        headerGrid.Children.Add(arrow);

        var img = new WpfControls.Image
        {
            Width = 192,
            Height = 100,
            Stretch = WpfMedia.Stretch.UniformToFill
        };
        WpfMedia.RenderOptions.SetBitmapScalingMode(img, WpfMedia.BitmapScalingMode.HighQuality);

        inner.Children.Add(headerGrid);
        inner.Children.Add(img);

        var clipBorder = new WpfControls.Border
        {
            Width = 192,
            CornerRadius = new Wpf.CornerRadius(12),
            Background = WpfHelpers.BlackBrush,
            ClipToBounds = true,
            Child = inner
        };
        clipBorder.Clip = WpfHelpers.Freeze(new WpfMedia.RectangleGeometry(new Wpf.Rect(0, 0, 192, 122), 12, 12));

        var btn = WpfHelpers.MakeModernButton(
            content: clipBorder,
            onClick: () => _onFocusPipTab(_activePipTabId),
            cornerRadius: 12,
            padding: new Wpf.Thickness(0),
            background: WpfHelpers.BlackBrush,
            hoverBackground: WpfHelpers.HexBrush("#FF181A20"),
            borderBrush: WpfHelpers.HexBrush("#29FFFFFF"),
            borderThickness: 0.9,
            toolTip: "Click to focus background browser tab",
            focusable: false);
        btn.HorizontalAlignment = Wpf.HorizontalAlignment.Center;
        btn.Margin = new Wpf.Thickness(0, 6, 0, 0);
        btn.Effect = WpfHelpers.MakeShadow(blurRadius: 14, shadowDepth: 6, opacity: 0.36);
        btn.Visibility = Wpf.Visibility.Collapsed;
        return (btn, title, img);
    }

    /// <summary>One plain question and two big buttons, the same card as on the Mac.</summary>
    private (WpfControls.Border Card, WpfControls.TextBlock Title, WpfControls.TextBlock Message, WpfControls.Border DetailBox,
        WpfControls.TextBlock Detail, WpfControls.TextBlock VoiceHint) BuildConfirmCard()
    {
        var title = new WpfControls.TextBlock
        {
            FontFamily = WpfHelpers.UiFont,
            FontSize = 17,
            FontWeight = Wpf.FontWeights.SemiBold,
            Foreground = WpfHelpers.WhiteBrush,
            TextWrapping = Wpf.TextWrapping.Wrap
        };
        var message = new WpfControls.TextBlock
        {
            FontFamily = WpfHelpers.UiFont,
            FontSize = 13,
            Foreground = WpfHelpers.HexBrush("#ADFFFFFF"),
            TextWrapping = Wpf.TextWrapping.Wrap,
            Margin = new Wpf.Thickness(0, 5, 0, 0)
        };

        // Long commands scroll, so nothing in them is ever cut off unseen.
        var detail = new WpfControls.TextBlock
        {
            Foreground = WpfHelpers.HexBrush("#EBFFFFFF"),
            TextWrapping = Wpf.TextWrapping.Wrap,
            Margin = new Wpf.Thickness(13, 11, 13, 11)
        };
        var detailBox = new WpfControls.Border
        {
            CornerRadius = new Wpf.CornerRadius(13),
            Background = WpfHelpers.HexBrush("#17FFFFFF"),
            Margin = new Wpf.Thickness(0, 14, 0, 0),
            Child = new WpfControls.ScrollViewer
            {
                MaxHeight = 104,
                VerticalScrollBarVisibility = WpfControls.ScrollBarVisibility.Auto,
                Focusable = false,
                Content = detail
            }
        };

        var buttons = BuildConfirmButtons(
            MakeConfirmButton("Deny", "#24FFFFFF", "#38FFFFFF", () => _onResolveConfirmation(false)),
            MakeConfirmButton("Allow", "#FF0A6EED", "#FF2A84F5", () =>
            {
                if (CanAcceptConfirmationApproval()) _onResolveConfirmation(true);
            }));

        var voiceHint = new WpfControls.TextBlock
        {
            Text = "Or just say \u201Callow\u201D or \u201Cdeny\u201D.",
            FontFamily = WpfHelpers.UiFont,
            FontSize = 12,
            Foreground = WpfHelpers.HexBrush("#8CFFFFFF"),
            Margin = new Wpf.Thickness(0, 13, 0, 0),
            HorizontalAlignment = Wpf.HorizontalAlignment.Center
        };

        var stack = new WpfControls.StackPanel();
        stack.Children.Add(title);
        stack.Children.Add(message);
        stack.Children.Add(detailBox);
        stack.Children.Add(buttons);
        stack.Children.Add(voiceHint);

        var card = new WpfControls.Border
        {
            CornerRadius = new Wpf.CornerRadius(26),
            Background = WpfHelpers.BlackBrush,
            BorderBrush = WpfHelpers.HexBrush("#21FFFFFF"),
            BorderThickness = new Wpf.Thickness(1),
            Padding = new Wpf.Thickness(19),
            Width = 340,
            Margin = new Wpf.Thickness(0, 6, 0, 0),
            HorizontalAlignment = Wpf.HorizontalAlignment.Center,
            Visibility = Wpf.Visibility.Collapsed,
            Effect = WpfHelpers.MakeShadow(blurRadius: 20, shadowDepth: 8, opacity: 0.44),
            Child = stack
        };
        return (card, title, message, detailBox, detail, voiceHint);
    }

    /// <summary>Buttons side by side, all equally wide.</summary>
    private static WpfControls.Grid BuildConfirmButtons(params WpfControls.Button[] buttons)
    {
        var grid = new WpfControls.Grid { Margin = new Wpf.Thickness(0, 18, 0, 0) };
        for (int i = 0; i < buttons.Length; i++)
        {
            grid.ColumnDefinitions.Add(new WpfControls.ColumnDefinition());
            buttons[i].Margin = new Wpf.Thickness(i == 0 ? 0 : 4, 0, i == buttons.Length - 1 ? 0 : 4, 0);
            WpfControls.Grid.SetColumn(buttons[i], i);
            grid.Children.Add(buttons[i]);
        }
        return grid;
    }

    private static WpfControls.Button MakeConfirmButton(string label, string fill, string hoverFill, Action onClick)
    {
        var button = WpfHelpers.MakeModernButton(
            content: label,
            onClick: onClick,
            cornerRadius: 19,
            padding: new Wpf.Thickness(0),
            background: WpfHelpers.HexBrush(fill),
            hoverBackground: WpfHelpers.HexBrush(hoverFill),
            pressedBackground: WpfHelpers.HexBrush(fill),
            foreground: WpfHelpers.WhiteBrush,
            borderBrush: WpfHelpers.TransparentBrush,
            fontSize: 14,
            focusable: false);
        button.Height = 38;
        return button;
    }

    private bool CanAcceptConfirmationApproval() =>
        _appState.PendingConfirmation is not null &&
        _lastConfirmation is not null &&
        DateTime.UtcNow - _confirmShownAtUtc >= ConfirmationClickCooldown;

    private void RunOnUi(Action action)
    {
        if (_disposed || Dispatcher.HasShutdownStarted || Dispatcher.HasShutdownFinished) return;
        if (Dispatcher.CheckAccess()) action();
        else Dispatcher.BeginInvoke(action);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _appState.PropertyChanged -= OnAppStatePropertyChanged;
        _appState.VoiceMeter.PropertyChanged -= OnVoiceMeterPropertyChanged;
        _guide.StateChanged -= OnGuideStateChanged;
        if (!Dispatcher.HasShutdownStarted && !Dispatcher.HasShutdownFinished)
        {
            void Cleanup()
            {
                _hideDebounceTimer.Stop();
                try { Close(); } catch { }
            }
            if (Dispatcher.CheckAccess()) Cleanup();
            else Dispatcher.BeginInvoke(new Action(Cleanup));
        }
    }
}
