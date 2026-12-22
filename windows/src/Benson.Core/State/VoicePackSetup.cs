namespace Benson.Core.State;

/// <summary>
/// First-run setup never waits for the voice pack: it finishes at once and the download continues in the
/// background. Until the pack is ready, typed commands work and voice uses the built-in engine (Earlybird,
/// or Windows Speech). These are the words setup shows while that happens.
/// </summary>
public static class VoicePackSetup
{
    public const string PrimaryButtonTitle = "Finish Setup";

    /// <summary>Detail line for the voice model row on the voice step.</summary>
    public static string ModelDetail(bool installed, bool downloading, string? statusNote, string packName, string sizeLabel)
    {
        if (installed) return $"{packName} installed ($0 offline).";
        string note = (statusNote ?? string.Empty).Trim();
        if (downloading)
            return note.Length > 0 ? $"{Sentence(note)} You can finish setup now." : $"Downloading {packName}. You can finish setup now.";
        if (note.StartsWith("Download failed", StringComparison.Ordinal) || note.EndsWith("download failed.", StringComparison.Ordinal))
            return $"{Sentence(note)} Finish Setup tries again in the background.";
        return $"{packName} ({sizeLabel}, $0) downloads in the background after setup. Voice works right away and gets more accurate when it finishes.";
    }

    /// <summary>One line for the last setup screen while the voice pack is on its way, or null once it is ready.</summary>
    public static string? PendingNote(bool installed, bool downloading)
    {
        if (installed) return null;
        string lead = downloading ? "The voice pack is downloading." : "The voice pack will download in the background.";
        return $"{lead} Voice and typed commands work now; voice gets more accurate when it finishes. Progress is in Settings > Voice.";
    }

    /// <summary>Shown when a download that setup handed to the background stops with setup closed.</summary>
    public const string DownloadStoppedReply =
        "The voice pack download stopped. Voice still works with the built-in engine, and Benson tries again next time it starts.";

    private static string Sentence(string raw)
    {
        string text = raw.TrimEnd('\u2026', '.', ' ');
        return text + ".";
    }
}
