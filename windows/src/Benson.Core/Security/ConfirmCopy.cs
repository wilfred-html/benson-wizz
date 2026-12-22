using Benson.Core.Models;

namespace Benson.Core.Security;

/// <summary>
/// The words on the confirmation card: a plain question, one plain sentence on why Benson asks, and exactly what
/// will be sent or run. <see cref="SafetyGate"/> writes its summaries and reasons for the log; this turns them into
/// words anyone can read, the same ones as on the Mac. A reason it does not know is shown as it is, so a new
/// warning is never hidden.
/// </summary>
/// <param name="DetailIsCode">Commands and scripts are shown in a fixed-width font, messages in the normal one.</param>
public sealed record ConfirmCopy(string Title, string Message, string Detail, bool DetailIsCode)
{
    public static ConfirmCopy For(PendingConfirmation pending)
    {
        string preview = (pending.CommandPreview ?? string.Empty).Trim();
        var (title, isCode, names) = Question((pending.Summary ?? string.Empty).Trim(), preview);
        // The title already says it: no box repeating the same word.
        return new ConfirmCopy(title, Explanation(pending.Reason ?? string.Empty), names ? string.Empty : preview, isCode);
    }

    private static (string Text, bool IsCode, bool NamesPreview) Question(string summary, string preview)
    {
        string low = summary.ToLowerInvariant();
        bool hasPreview = preview.Length > 0;
        string? Rest(string prefix) =>
            low.StartsWith(prefix, StringComparison.Ordinal) && summary[prefix.Length..].Trim() is { Length: > 0 } tail ? tail : null;

        switch (low)
        {
            case "run automation script": return ("Run this script?", true, false);
            case "run browser script": return ("Run this script on the page?", true, false);
            case "watch screen": return ("Keep watching your screen?", false, false);
            case "schedule a reminder": return ("Set this reminder?", false, false);
        }
        if (hasPreview && Rest("run ") is { } run && run.Contains(':'))
            return (low.StartsWith("run script:", StringComparison.Ordinal) ? "Run this script?" : "Run this command?", true, false);
        if (hasPreview && Rest("schedule:") is not null) return ("Do this later, by itself?", false, false);
        if (Rest("send in ") is { } place) return ($"Send this in {place}?", false, false);
        if ((Rest("open url on ") ?? Rest("open local url ")) is { } host) return ($"Open {host}?", false, false);
        if (Rest("fetch ") is { } page) return ($"Read {page}?", false, false);
        if (Rest("menu ") is { } item) return ($"Choose {Curly(item)}?", false, summary.Contains($"\"{preview}\"", StringComparison.Ordinal));
        if (Rest("press ") is { } press)
        {
            // "ctrl+d in File Explorer": the keys as they are printed on a keyboard, the app as it is.
            int keysEnd = press.IndexOf(' ');
            string keys = keysEnd < 0 ? press : press[..keysEnd];
            return ($"Press {string.Join('+', keys.Split('+').Select(KeyName))}{(keysEnd < 0 ? string.Empty : press[keysEnd..])}?", false, true);
        }
        if (summary.Length == 0) return ("Go ahead?", false, false);
        bool names = summary.Contains($"\"{preview}\"", StringComparison.Ordinal) || summary == $"Open {preview}";
        return (Curly(summary) + (summary[^1] is '?' or '!' ? string.Empty : "?"), false, names);
    }

    private static string KeyName(string key) => key.Length == 0 ? key : char.ToUpperInvariant(key[0]) + key[1..];

    /// <summary>Straight quotes around a name become curly ones.</summary>
    private static string Curly(string text)
    {
        bool open = false;
        return string.Concat(text.Select(c => c != '"' ? c : (open = !open) ? '\u201C' : '\u201D'));
    }

    /// <summary>The more serious a warning, the earlier it is matched.</summary>
    private static readonly (string[] Match, string Text)[] Explanations =
    [
        (["submits a form"], "This sends the form. You may not be able to take it back."),
        (["url data exfiltration"], "This link may carry your information to another site."),
        (["encoded-looking subdomain"], "This link looks suspicious, and you didn\u2019t ask for it."),
        (["encoded shell command"], "This command is written in a code that hides what it does."),
        (["unrequested", "did not ask for"], "You didn\u2019t ask for this site. It came up while Benson was reading a page."),
        (["cookies/storage"], "It can read or send information from this page."),
        (["private-network"], "This address may be on your own network. It came up while Benson was reading a page."),
        (["after web", "web-tainted", "after viewing", "after reading web", "web or message content"],
            "Benson was just reading a page or message, so it\u2019s checking that this is really what you want."),
        (["irreversible delete"], "This can\u2019t be undone."),
        (["deleting file in explorer"], "You can usually get it back from the Recycle Bin."),
        (["sends this message"], "It goes out as soon as you allow it."),
        (["run later by itself"], "Benson will run it later without asking again."),
        (["follow-up command"], "When it sees what you described, Benson will act on it."),
        (["watcher condition"], "What it would look for may be private."),
        (["ui action", "menu item"], "This might send, delete or pay for something."),
        (["data-exfiltrating"], "This could delete something, change your computer or send your information elsewhere."),
        (["outbound script"], "This could delete or change something on your computer."),
        (["metacharacters", "non-read-only"], "This could change something on your computer.")
    ];

    private static string Explanation(string reason)
    {
        string low = reason.ToLowerInvariant();
        return Explanations.FirstOrDefault(e => e.Match.Any(m => low.Contains(m, StringComparison.Ordinal))).Text ?? reason.Trim();
    }
}
