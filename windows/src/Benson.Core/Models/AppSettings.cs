using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Benson.Core.Models;

/// <summary>
/// What Benson saves in settings.json. Settings that became automatic or were removed are not here: a value an
/// older version saved for one (SttMode, ParakeetModelChoice, EnablePrivacyShield, ConfirmSends and the rest) is
/// ignored when the file loads, so it can never switch an automatic behaviour back (see <c>AppState</c>).
/// </summary>
public sealed class AppSettings
{
    public const string DefaultExcludedApps = "1Password, Bitwarden, KeePass, KeePassXC, Dashlane, LastPass, Proton Pass, Signal, Windows Security";

    public const string TunedOpenAIModel = "gpt-6-luna";
    public const string TunedAnthropicModel = "claude-haiku-5-5";

    public LLMProviderChoice ProviderChoice { get; set; } = LLMProviderChoice.Anthropic;
    /// <summary>Fast, Balanced or Thorough (Lowest, Medium or High). A saved Low reads as Lowest and Max as High.</summary>
    public ReasoningEffortLevel ReasoningEffort { get; set; } = ReasoningEffortLevel.Lowest;
    public string WakeWord { get; set; } = "benson";
    public bool EnableChimes { get; set; } = true;
    /// <summary>
    /// "Update automatically": install new releases on quit or when idle. Off until the user says yes; Benson then only
    /// announces them.
    /// </summary>
    public bool UpdatesAutomatically { get; set; } = false;
    /// <summary>Benson has asked about it (<c>UpdateText.Question</c>), which it does once. Not a setting.</summary>
    public bool UpdateQuestionAsked { get; set; } = false;
    public DarianVoiceChoice VoiceReplyChoice { get; set; } = DarianVoiceChoice.Off;
    public bool BackgroundModeEnabled { get; set; } = false;
    /// <summary>The Hidden apps and sites list: app names and site hosts, comma separated.</summary>
    public string ExcludedPrivacyApps { get; set; } = DefaultExcludedApps;
    public bool EnableBrowserCdp { get; set; } = false;
    /// <summary>The browser's debugging port (Windows). Linux reads it from the browser instead.</summary>
    public int CdpPort { get; set; } = 9222;
    /// <summary>Confirm before risky actions. Sending a message follows it too.</summary>
    public bool RequireVoiceConfirmation { get; set; } = true;
    public bool HasCompletedOnboarding { get; set; } = false;
    /// <summary>Setup finished before the voice pack did; the download resumes after a relaunch.</summary>
    public bool VoicePackPendingFromSetup { get; set; } = false;
    public PushToTalkTrigger PushToTalkTrigger { get; set; } = PushToTalkTrigger.Off;
    public PushToTalkMode PushToTalkMode { get; set; } = PushToTalkMode.Command;
    public bool EnableSystemAudioEar { get; set; } = false;
    public bool StealthOnScreenShare { get; set; } = false;
    public CommandBarHotkey CommandBarHotkey { get; set; } = CommandBarHotkey.AltSpace;
    public AbortHotkey AbortHotkey { get; set; } = AbortHotkey.AltEsc;
    public bool EnableTtsBargeIn { get; set; } = false;

    // The tuned Anthropic and OpenAI models: never read from or written to disk, so a model typed into an older
    // version can never replace them. A headless run may still set them for itself.
    [JsonIgnore] public string OpenAIFastModel { get; set; } = TunedOpenAIModel;
    [JsonIgnore] public string OpenAIVisionModel { get; set; } = TunedOpenAIModel;
    [JsonIgnore] public string OpenAIDeepModel { get; set; } = TunedOpenAIModel;
    [JsonIgnore] public string AnthropicFastModel { get; set; } = TunedAnthropicModel;
    [JsonIgnore] public string AnthropicDeepModel { get; set; } = TunedAnthropicModel;
    public string OpenRouterModelId { get; set; } = "anthropic/claude-haiku-5.5";
    public string CustomBaseUrl { get; set; } = "https://openrouter.ai/api/v1";
    public string CustomModelId { get; set; } = "anthropic/claude-haiku-5-5";
    public ModelCoordinateSpace CustomCoordinateSpace { get; set; } = ModelCoordinateSpace.Auto;

    /// <summary>
    /// "Terminal and script commands": PowerShell or bash commands and scripts the model runs. Benson's own instant
    /// app and tab shortcuts never depend on it.
    /// </summary>
    public bool AllowShellCommands { get; set; } = true;
    /// <summary>OpenAI only: GPT-6 Terra for screenshot turns.</summary>
    public bool UseOpenAITerraForVision { get; set; } = false;
    /// <summary>Anthropic only: Claude's built-in web search.</summary>
    public bool EnableAnthropicWebSearch { get; set; } = false;
    public string? SelectedAudioInputDeviceId { get; set; } = null;
    public bool ListeningEnabled { get; set; } = true;
    public string StatusPillPlacement { get; set; } = "topCenter";
    public bool AlwaysShowCommandBar { get; set; } = true;

    public List<DailyUsageBucket> MonthlyUsageBuckets { get; set; } = [];
    /// <summary>Benson stops before the next paid model call once today's spend reaches this (see <c>SpendingGuard</c>).</summary>
    public double DailySpendLimitUsd { get; set; } = Benson.Core.Brain.SpendingGuard.DefaultDailyLimitUsd;
}

/// <summary>
/// Reads enum settings by name, ignoring case. A name this version does not know (or a number out of range) reads
/// as the enum's first value, which is each setting's default, so one stale value never stops the rest of the
/// file from loading. Writes the name.
/// </summary>
internal sealed class TolerantEnumConverterFactory : JsonConverterFactory
{
    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsEnum;

    public override JsonConverter CreateConverter(Type typeToConvert, JsonSerializerOptions options) =>
        (JsonConverter)Activator.CreateInstance(typeof(TolerantEnumConverter<>).MakeGenericType(typeToConvert))!;

    private sealed class TolerantEnumConverter<T> : JsonConverter<T> where T : struct, Enum
    {
        public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        {
            switch (reader.TokenType)
            {
                case JsonTokenType.String:
                {
                    string raw = (reader.GetString() ?? string.Empty).Trim();
                    bool numeric = raw.Length > 0 && (char.IsAsciiDigit(raw[0]) || raw[0] is '-' or '+');
                    return !numeric && Enum.TryParse<T>(raw, ignoreCase: true, out var named) && Enum.IsDefined(named)
                        ? named
                        : default;
                }
                case JsonTokenType.Number:
                {
                    if (reader.TryGetInt32(out int n))
                    {
                        var value = (T)Enum.ToObject(typeof(T), n);
                        if (Enum.IsDefined(value)) return value;
                    }
                    return default;
                }
                case JsonTokenType.StartObject:
                case JsonTokenType.StartArray:
                    reader.Skip();
                    return default;
                default:
                    return default;
            }
        }

        public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options) =>
            writer.WriteStringValue(value.ToString());
    }
}

public static class BensonPaths
{
    public static string DataDirectory
    {
        get
        {
            var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (string.IsNullOrEmpty(local))
                local = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (string.IsNullOrEmpty(local))
                local = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            if (string.IsNullOrEmpty(local))
                throw new InvalidOperationException("Unable to resolve a private user data directory.");
            return Path.Combine(local, "Benson");
        }
    }

    public static string SettingsFilePath => Path.Combine(DataDirectory, "settings.json");
    public static string MemoryFilePath => Path.Combine(DataDirectory, "memory.md");
    public static string ShortcutsFilePath => Path.Combine(DataDirectory, "shortcuts.md");
    public static string LogsDirectory => Path.Combine(DataDirectory, "Logs");
    public static string EventsLogPath => Path.Combine(LogsDirectory, "events.log");
    public static string ModelsDirectory => Path.Combine(DataDirectory, "Models");
    public static string SileroVadModelPath => Path.Combine(ModelsDirectory, "silero-vad", "silero_vad.onnx");
    public static readonly string[] ParakeetRequiredFiles =
    [
        "encoder.int8.onnx",
        "decoder.int8.onnx",
        "joiner.int8.onnx",
        "tokens.txt"
    ];

    public static string ParakeetModelDirectoryFor(ParakeetModelChoice choice) =>
        Path.Combine(ModelsDirectory, choice.ArchiveDirectoryName());

    public static string ParakeetModelDirectory =>
        ParakeetModelDirectoryFor(ParakeetModelChoice.MultilingualV3);

    public static bool IsParakeetModelInstalled(ParakeetModelChoice choice)
    {
        try
        {
            string dir = ParakeetModelDirectoryFor(choice);
            if (!Directory.Exists(dir)) return false;
            foreach (string file in ParakeetRequiredFiles)
            {
                var fi = new FileInfo(Path.Combine(dir, file));
                if (!fi.Exists || fi.Length == 0) return false;
            }
            return true;
        }
        catch
        {
            return false;
        }
    }
    public static string DesktopDirectory
    {
        get
        {
            var d = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            return string.IsNullOrEmpty(d) ? DataDirectory : d;
        }
    }
}

public static class SettingsStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        Converters = { new TolerantEnumConverterFactory() }
    };

    private static readonly object Sync = new();

    public static AppSettings Load(string? path = null)
    {
        var file = path ?? BensonPaths.SettingsFilePath;
        lock (Sync)
        {
            try
            {
                if (!File.Exists(file)) return new AppSettings();
                var json = File.ReadAllText(file);
                var parsed = JsonSerializer.Deserialize<AppSettings>(json, JsonOptions) ?? new AppSettings();
                Normalize(parsed);
                return parsed;
            }
            catch
            {
                return new AppSettings();
            }
        }
    }

    public static void Save(AppSettings settings, string? path = null)
    {
        var file = path ?? BensonPaths.SettingsFilePath;
        lock (Sync)
        {
            string? tmp = null;
            try
            {
                var dir = Path.GetDirectoryName(file);
                if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);

                var destInfo = new FileInfo(file);
                if ((destInfo.Exists && (destInfo.Attributes & FileAttributes.ReparsePoint) != 0) ||
                    destInfo.LinkTarget is not null)
                    return;

                tmp = $"{file}.{Guid.NewGuid():N}.tmp";
                var json = JsonSerializer.Serialize(settings, JsonOptions);
                var bytes = Encoding.UTF8.GetBytes(json);

                var options = new FileStreamOptions
                {
                    Mode = FileMode.CreateNew,
                    Access = FileAccess.Write,
                    Share = FileShare.None,
                    PreallocationSize = bytes.Length
                };
                if (!OperatingSystem.IsWindows())
                {
                    options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
                }

                using (var fs = new FileStream(tmp, options))
                {
                    fs.Write(bytes, 0, bytes.Length);
                }

                File.Move(tmp, file, overwrite: true);
            }
            catch
            {
                if (tmp is not null)
                {
                    try { if (File.Exists(tmp)) File.Delete(tmp); } catch { }
                }
                // Non-fatal persistence error
            }
        }
    }

    private static void Normalize(AppSettings s)
    {
        if (s.ProviderChoice == LLMProviderChoice.Auto || !Enum.IsDefined(s.ProviderChoice)) s.ProviderChoice = LLMProviderChoice.Anthropic;
        // Effort has three levels: Low (the same as Lowest) becomes Fast, Max becomes Thorough.
        s.ReasoningEffort = s.ReasoningEffort.Folded();
        if (!Enum.IsDefined(s.CustomCoordinateSpace)) s.CustomCoordinateSpace = ModelCoordinateSpace.Auto;
        if (s.CdpPort is < 1024 or > 65535) s.CdpPort = 9222;
        if (string.IsNullOrWhiteSpace(s.WakeWord)) s.WakeWord = "benson";
        s.ExcludedPrivacyApps ??= AppSettings.DefaultExcludedApps;
        if (string.IsNullOrWhiteSpace(s.OpenRouterModelId)) s.OpenRouterModelId = "anthropic/claude-haiku-5.5";
        if (string.IsNullOrWhiteSpace(s.CustomBaseUrl)) s.CustomBaseUrl = "https://openrouter.ai/api/v1";
        if (string.IsNullOrWhiteSpace(s.CustomModelId)) s.CustomModelId = "anthropic/claude-haiku-5-5";
        if (string.IsNullOrWhiteSpace(s.SelectedAudioInputDeviceId)) s.SelectedAudioInputDeviceId = null;
        if (string.IsNullOrWhiteSpace(s.StatusPillPlacement)) s.StatusPillPlacement = "topCenter";
        s.MonthlyUsageBuckets = RollingUsageLedger.Pruned(s.MonthlyUsageBuckets ?? []);
        s.DailySpendLimitUsd = Benson.Core.Brain.SpendingGuard.SanitizedDailyLimit(s.DailySpendLimitUsd);
    }
}
