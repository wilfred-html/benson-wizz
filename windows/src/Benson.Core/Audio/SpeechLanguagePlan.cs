using System.Globalization;
using System.Runtime.InteropServices;
using Benson.Core.Models;

namespace Benson.Core.Audio;

/// <summary>
/// Which voice pack Benson uses and which engine transcribes commands, from the languages the person uses. Not a
/// setting; pure, so it can be tested.
///
/// The Parakeet voice pack is English (v2) when every preferred language is English and Multilingual (v3, the
/// Mac's "Ultra") otherwise; a model already on disk that covers every preferred language is kept instead of
/// downloading the other one. Commands in a language the voice pack does not cover are transcribed by the system
/// speech engine when it has that language (Windows Speech; Linux has none), while Earlybird still hears the wake
/// phrase.
/// </summary>
public sealed record SpeechLanguagePlan(IReadOnlyList<string> PreferredLanguages, IReadOnlySet<string> SystemEngineLanguages)
{
    /// <summary>The 25 languages Parakeet Multilingual transcribes (two-letter codes).</summary>
    public static readonly IReadOnlySet<string> ParakeetMultilingualLanguages = new HashSet<string>(StringComparer.Ordinal)
    {
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt", "mt", "pl", "pt",
        "ro", "ru", "sk", "sl", "es", "sv", "uk"
    };

    /// <summary>The plan for this computer's preferred languages, with no system speech engine.</summary>
    public static SpeechLanguagePlan ForSystem(IReadOnlySet<string>? systemEngineLanguages = null) =>
        new(SystemPreferredLanguages(), systemEngineLanguages ?? new HashSet<string>(StringComparer.Ordinal));

    /// <summary>"en-US", "pt_BR.UTF-8" and "zh-Hans-CN" become "en", "pt" and "zh"; "C" and "POSIX" become "en".</summary>
    public static string LanguageCode(string? tag)
    {
        var t = (tag ?? string.Empty).Trim();
        int cut = t.IndexOfAny(['-', '_', '.', '@']);
        if (cut >= 0) t = t[..cut];
        t = t.ToLowerInvariant();
        if (t is "c" or "posix") return "en";
        return t.Length is >= 2 and <= 3 && t.All(char.IsAsciiLetter) ? t : string.Empty;
    }

    private IEnumerable<string> Codes => PreferredLanguages.Select(LanguageCode).Where(c => c.Length > 0);

    /// <summary>True when every preferred language is English (or none is known).</summary>
    public bool IsEnglishOnly => Codes.All(c => c == "en");

    /// <summary>The language the person most likely speaks: the first preferred one, or English.</summary>
    public string PrimaryLanguage => Codes.FirstOrDefault() ?? "en";

    /// <summary>The first preferred language tag as written ("ja-JP"), for picking a system recognizer.</summary>
    public string PrimaryLanguageTag =>
        PreferredLanguages.FirstOrDefault(t => LanguageCode(t).Length > 0)?.Trim().Replace('_', '-') ?? "en-US";

    public bool ParakeetCoversPrimaryLanguage => ParakeetMultilingualLanguages.Contains(PrimaryLanguage);

    /// <summary>
    /// Commands go to the system speech engine only for a primary language the voice pack does not cover and the
    /// system engine does.
    /// </summary>
    public bool UsesSystemEngineForCommands =>
        !ParakeetCoversPrimaryLanguage && SystemEngineLanguages.Contains(PrimaryLanguage);

    /// <summary>
    /// English (v2) when every preferred language is English, Multilingual (v3) otherwise. An English-only person
    /// who already has only Multilingual keeps it: it covers English too, so nothing is downloaded again.
    /// </summary>
    public ParakeetModelChoice ParakeetChoice(bool hasV2Cached, bool hasV3Cached)
    {
        if (!IsEnglishOnly) return ParakeetModelChoice.MultilingualV3;
        if (hasV3Cached && !hasV2Cached) return ParakeetModelChoice.MultilingualV3;
        return ParakeetModelChoice.EnglishV2;
    }

    /// <summary>
    /// The person's preferred UI languages, most preferred first: Windows' preferred language list, or on Linux
    /// LANGUAGE, LC_ALL, LC_MESSAGES and LANG; otherwise the current UI culture.
    /// </summary>
    public static IReadOnlyList<string> SystemPreferredLanguages()
    {
        var found = new List<string>();
        void Add(string? tag)
        {
            var t = (tag ?? string.Empty).Trim();
            if (LanguageCode(t).Length > 0 && !found.Contains(t, StringComparer.OrdinalIgnoreCase)) found.Add(t);
        }

        try
        {
            if (OperatingSystem.IsWindows())
            {
                foreach (var tag in WindowsPreferredUiLanguages()) Add(tag);
            }
            else
            {
                foreach (var name in new[] { "LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG" })
                {
                    var value = Environment.GetEnvironmentVariable(name);
                    if (string.IsNullOrWhiteSpace(value)) continue;
                    foreach (var part in value.Split(':', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                        Add(part);
                    // LANGUAGE lists every language in order; the others name one, the first set wins.
                    if (found.Count > 0) break;
                }
            }
        }
        catch
        {
        }

        if (found.Count == 0)
        {
            try { Add(CultureInfo.CurrentUICulture.Name); } catch { }
        }
        return found.Count == 0 ? ["en-US"] : found;
    }

    private const uint MuiLanguageName = 0x8;

    [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
    private static extern unsafe bool GetUserPreferredUILanguages(uint dwFlags, out uint pulNumLanguages, char* pwszLanguagesBuffer, ref uint pcchLanguagesBuffer);

    private static unsafe List<string> WindowsPreferredUiLanguages()
    {
        var result = new List<string>();
        uint size = 0;
        if (!GetUserPreferredUILanguages(MuiLanguageName, out _, null, ref size) || size is 0 or > 4096)
            return result;
        var buffer = new char[size];
        fixed (char* p = buffer)
        {
            if (!GetUserPreferredUILanguages(MuiLanguageName, out _, p, ref size)) return result;
        }
        foreach (var tag in new string(buffer, 0, (int)Math.Min(size, (uint)buffer.Length)).Split('\0', StringSplitOptions.RemoveEmptyEntries))
            result.Add(tag);
        return result;
    }
}
