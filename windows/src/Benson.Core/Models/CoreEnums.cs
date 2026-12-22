using System.Text.Json.Serialization;

namespace Benson.Core.Models;

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum LLMProviderChoice
{
    Auto,
    Anthropic,
    OpenAI,
    Custom,
    OpenRouter
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum JarvisPhase
{
    Sleeping,
    Listening,
    Thinking,
    Acting,
    Confirming,
    Error,
    Paused
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum HUDDrawingKind
{
    Circle,
    Box,
    Arrow,
    Line,
    Highlight,
    Label,
    Ripple
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum PushToTalkTrigger
{
    Off,
    RightCtrlAlt,
    RightAlt,
    F13Key
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum PushToTalkMode
{
    Command,
    SmartDictation
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum CommandBarHotkey
{
    AltSpace,
    CtrlShiftSpace,
    CtrlSpace,
    AltJ
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum AbortHotkey
{
    AltEsc,
    CtrlEsc,
    DoubleEscOnly
}

/// <summary>
/// The speech engine in use. Not a setting: Benson picks it (see <c>AppState.SttMode</c>). Earlybird hears the
/// wake phrase and the Parakeet voice pack transcribes commands; the system engine is used only when the
/// Earlybird weights are missing.
/// </summary>
[JsonConverter(typeof(JsonStringEnumConverter))]
public enum STTProviderMode
{
    WindowsLocal,
    Earlybird,
    Parakeet
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum ParakeetModelChoice
{
    EnglishV2,
    MultilingualV3
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum DarianVoiceChoice
{
    Off,
    Pico,
    Nano,
    Clear
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum ModelTier
{
    Fast,
    Vision,
    Deep
}

/// <summary>
/// Reasoning effort. Settings offer three levels, Fast, Balanced and Thorough (Lowest, Medium and High); Low and
/// Max stay only so an old saved value or a spoken "max effort" still reads, and are folded into the nearest of
/// the three (see <see cref="CoreEnumExtensions.Folded"/>).
/// </summary>
[JsonConverter(typeof(JsonStringEnumConverter))]
public enum ReasoningEffortLevel
{
    Lowest,
    Low,
    Medium,
    High,
    Max
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum ModelCoordinateSpace
{
    Auto,
    Pixels,
    Normalized1000,
    Normalized1
}

public enum WindowTileLayout
{
    LeftHalf,
    RightHalf,
    Maximize
}

public enum SoundCue
{
    Wake,
    Done,
    Confirm,
    Abort
}

public enum SecretAccount
{
    OpenAI,
    Anthropic,
    Custom,
    Jev,
    GeminiDecision,
    OpenRouter
}

public enum ScrollDirection
{
    Up,
    Down,
    Left,
    Right
}

public enum ScrollMagnitude
{
    Small,
    Normal,
    Large,
    Extreme
}

public static class CoreEnumExtensions
{
    public static string DisplayName(this LLMProviderChoice choice) => choice switch
    {
        LLMProviderChoice.Auto => "Auto",
        LLMProviderChoice.Anthropic => "Anthropic",
        LLMProviderChoice.OpenAI => "OpenAI",
        LLMProviderChoice.OpenRouter => "OpenRouter",
        LLMProviderChoice.Custom => "Custom",
        _ => choice.ToString()
    };

    public static string ToWireValue(this LLMProviderChoice choice) => choice switch
    {
        LLMProviderChoice.Auto => "auto",
        LLMProviderChoice.Anthropic => "anthropic",
        LLMProviderChoice.OpenAI => "openai",
        LLMProviderChoice.OpenRouter => "openrouter",
        LLMProviderChoice.Custom => "custom",
        _ => choice.ToString().ToLowerInvariant()
    };

    public static LLMProviderChoice? FromWireValue(string? value) =>
        (value ?? string.Empty).Trim().ToLowerInvariant() switch
        {
            "auto" => LLMProviderChoice.Auto,
            "anthropic" => LLMProviderChoice.Anthropic,
            "openai" => LLMProviderChoice.OpenAI,
            "openrouter" => LLMProviderChoice.OpenRouter,
            "custom" => LLMProviderChoice.Custom,
            _ => null
        };

    public static string DisplayName(this PushToTalkTrigger trigger) => trigger switch
    {
        PushToTalkTrigger.Off => "Off",
        PushToTalkTrigger.RightCtrlAlt => "Right Ctrl + Alt",
        PushToTalkTrigger.RightAlt => "Right Alt",
        PushToTalkTrigger.F13Key => "F13 / Copilot Key",
        _ => trigger.ToString()
    };

    public static string DisplayName(this PushToTalkMode mode) => mode switch
    {
        PushToTalkMode.Command => "Voice Command",
        PushToTalkMode.SmartDictation => "Smart Dictation",
        _ => mode.ToString()
    };

    public static string DisplayName(this CommandBarHotkey hk) => hk switch
    {
        CommandBarHotkey.AltSpace => "Alt + Space",
        CommandBarHotkey.CtrlShiftSpace => "Ctrl + Shift + Space",
        CommandBarHotkey.CtrlSpace => "Ctrl + Space",
        CommandBarHotkey.AltJ => "Alt + J",
        _ => hk.ToString()
    };

    public static string DisplayName(this AbortHotkey hk) => hk switch
    {
        AbortHotkey.AltEsc => "Alt + Esc / Esc\u00d72",
        AbortHotkey.CtrlEsc => "Ctrl + Esc / Esc\u00d72",
        AbortHotkey.DoubleEscOnly => "Esc\u00d72 only",
        _ => hk.ToString()
    };

    public static string ShortLabel(this STTProviderMode mode) => mode switch
    {
        STTProviderMode.WindowsLocal => "Windows",
        STTProviderMode.Earlybird => "Earlybird",
        STTProviderMode.Parakeet => "Parakeet",
        _ => mode.ToString()
    };

    public static bool RequiresParakeet(this STTProviderMode mode) =>
        mode is STTProviderMode.Earlybird or STTProviderMode.Parakeet;

    public static bool UsesEarlybirdTriggerWhenAvailable(this STTProviderMode mode) =>
        mode != STTProviderMode.WindowsLocal;

    public static string DisplayName(this ParakeetModelChoice choice) => choice switch
    {
        ParakeetModelChoice.EnglishV2 => "English (v2)",
        ParakeetModelChoice.MultilingualV3 => "Multilingual (v3)",
        _ => choice.ToString()
    };

    public static string ShortName(this ParakeetModelChoice choice) => choice switch
    {
        ParakeetModelChoice.EnglishV2 => "Parakeet v2",
        ParakeetModelChoice.MultilingualV3 => "Parakeet v3",
        _ => "Parakeet"
    };

    public static string ArchiveDirectoryName(this ParakeetModelChoice choice) => choice switch
    {
        ParakeetModelChoice.EnglishV2 => "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8",
        ParakeetModelChoice.MultilingualV3 => "sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8",
        _ => "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8"
    };

    public static string ApproxDownloadLabel(this ParakeetModelChoice choice) => choice switch
    {
        ParakeetModelChoice.EnglishV2 => "~460 MB",
        ParakeetModelChoice.MultilingualV3 => "~640 MB",
        _ => "~460 MB"
    };

    public static string DisplayName(this DarianVoiceChoice voice) => voice switch
    {
        DarianVoiceChoice.Off => "Off",
        DarianVoiceChoice.Pico => "Pico",
        DarianVoiceChoice.Nano => "Nano",
        DarianVoiceChoice.Clear => "Clear",
        _ => voice.ToString()
    };

    public static string? HelperBinaryName(this DarianVoiceChoice voice) => voice switch
    {
        DarianVoiceChoice.Off => null,
        DarianVoiceChoice.Pico => "darian-pico.exe",
        DarianVoiceChoice.Nano => "darian-nano.exe",
        DarianVoiceChoice.Clear => "darian-clear.exe",
        _ => null
    };

    /// <summary>The three levels Settings offer, in order: Fast, Balanced, Thorough.</summary>
    public static readonly ReasoningEffortLevel[] SettingLevels =
        [ReasoningEffortLevel.Lowest, ReasoningEffortLevel.Medium, ReasoningEffortLevel.High];

    /// <summary>
    /// The level as one of the three Settings offer: Low (the same as Lowest) becomes Lowest, Max becomes High,
    /// and an undefined value becomes Lowest.
    /// </summary>
    public static ReasoningEffortLevel Folded(this ReasoningEffortLevel level) => level switch
    {
        ReasoningEffortLevel.Medium => ReasoningEffortLevel.Medium,
        ReasoningEffortLevel.High or ReasoningEffortLevel.Max => ReasoningEffortLevel.High,
        _ => ReasoningEffortLevel.Lowest
    };

    public static string ShortLabel(this ReasoningEffortLevel level) => level.DisplayName();

    public static string DisplayName(this ReasoningEffortLevel level) => level.Folded() switch
    {
        ReasoningEffortLevel.Medium => "Balanced",
        ReasoningEffortLevel.High => "Thorough",
        _ => "Fast"
    };

    /// <summary>Moves up or down among Fast, Balanced and Thorough.</summary>
    public static ReasoningEffortLevel Stepped(this ReasoningEffortLevel level, int delta)
    {
        int idx = Array.IndexOf(SettingLevels, level.Folded());
        return SettingLevels[Math.Clamp(idx + delta, 0, SettingLevels.Length - 1)];
    }

    public static string AnthropicValue(this ReasoningEffortLevel level, string modelId, ModelTier tier) => level switch
    {
        ReasoningEffortLevel.Lowest => tier == ModelTier.Deep ? "medium" : "low",
        ReasoningEffortLevel.Low => tier == ModelTier.Deep ? "medium" : "low",
        ReasoningEffortLevel.Medium => "medium",
        ReasoningEffortLevel.High => "high",
        ReasoningEffortLevel.Max => "max",
        _ => "low"
    };

    public static string OpenAIValue(this ReasoningEffortLevel level, string modelId, ModelTier tier)
    {
        var m = (modelId ?? string.Empty).ToLowerInvariant();
        if (m.Contains("terra"))
        {
            return level switch
            {
                ReasoningEffortLevel.Lowest => "none",
                ReasoningEffortLevel.Low => "low",
                ReasoningEffortLevel.Medium => "medium",
                ReasoningEffortLevel.High => "high",
                ReasoningEffortLevel.Max => "xhigh",
                _ => "low"
            };
        }
        if (m.Contains("luna"))
        {
            return level switch
            {
                ReasoningEffortLevel.Lowest => "none",
                ReasoningEffortLevel.Low => "low",
                ReasoningEffortLevel.Medium => "medium",
                ReasoningEffortLevel.High or ReasoningEffortLevel.Max => "high",
                _ => "low"
            };
        }
        return level switch
        {
            ReasoningEffortLevel.Lowest => tier == ModelTier.Deep ? "medium" : "low",
            ReasoningEffortLevel.Low => "low",
            ReasoningEffortLevel.Medium => "medium",
            ReasoningEffortLevel.High => "high",
            ReasoningEffortLevel.Max => "xhigh",
            _ => "low"
        };
    }

    public static string? CustomOpenAIValue(this ReasoningEffortLevel level, bool isLocal)
    {
        _ = isLocal;
        return level switch
        {
            ReasoningEffortLevel.Lowest => null,
            ReasoningEffortLevel.Low => "low",
            ReasoningEffortLevel.Medium => "medium",
            ReasoningEffortLevel.High => "high",
            ReasoningEffortLevel.Max => "high",
            _ => "low"
        };
    }

    public static string ShortLabel(this ModelCoordinateSpace space) => space switch
    {
        ModelCoordinateSpace.Auto => "Auto",
        ModelCoordinateSpace.Pixels => "Pixels",
        ModelCoordinateSpace.Normalized1000 => "0-1000",
        ModelCoordinateSpace.Normalized1 => "0-1",
        _ => "Auto"
    };

    public static ModelCoordinateSpace Resolve(this ModelCoordinateSpace space, string? modelId, string? baseUrl = null)
    {
        if (space != ModelCoordinateSpace.Auto) return space;
        var m = (modelId ?? string.Empty).ToLowerInvariant();
        var u = (baseUrl ?? string.Empty).ToLowerInvariant();
        if (m.Contains("moondream", StringComparison.Ordinal))
            return ModelCoordinateSpace.Normalized1;
        bool is1000 = m.Contains("gemini", StringComparison.Ordinal)
            || u.Contains("googleapis.com", StringComparison.Ordinal)
            || u.Contains("gemini", StringComparison.Ordinal)
            || m.Contains("qwen3", StringComparison.Ordinal)
            || m.Contains("qwen-3", StringComparison.Ordinal)
            || m.Contains("qwen-ui", StringComparison.Ordinal)
            || m.Contains("holo1", StringComparison.Ordinal)
            || m.Contains("holo2", StringComparison.Ordinal)
            || m.Contains("holo3", StringComparison.Ordinal)
            || m.Contains("holo4", StringComparison.Ordinal)
            || m.Contains("hcompany/holo", StringComparison.Ordinal)
            || m.Contains("gui-owl", StringComparison.Ordinal)
            || m.Contains("mai-ui", StringComparison.Ordinal)
            || m.Contains("ui-venus", StringComparison.Ordinal);
        return is1000 ? ModelCoordinateSpace.Normalized1000 : ModelCoordinateSpace.Pixels;
    }

    public static bool SupportsThinkingToggle(string? modelId)
    {
        var m = (modelId ?? string.Empty).ToLowerInvariant();
        return m.Contains("qwen3", StringComparison.Ordinal)
            || m.Contains("qwen-3", StringComparison.Ordinal)
            || m.Contains("holo3", StringComparison.Ordinal)
            || m.Contains("holo4", StringComparison.Ordinal);
    }

    public static string KeyName(this SecretAccount account) => account switch
    {
        SecretAccount.OpenAI => "openai_api_key",
        SecretAccount.Anthropic => "anthropic_api_key",
        SecretAccount.Custom => "custom_api_key",
        SecretAccount.OpenRouter => "openrouter_api_key",
        SecretAccount.Jev => "jev_api_key",
        SecretAccount.GeminiDecision => "gemini_decision_api_key",
        _ => account.ToString().ToLowerInvariant()
    };
}
