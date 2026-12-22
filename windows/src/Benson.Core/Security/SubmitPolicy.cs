namespace Benson.Core.Security;

/// <summary>
/// When pressing the button that sends a form on a website needs a yes. A job application, an order or a contact form
/// can rarely be taken back, so Benson asks unless the user just said to submit it. The same rules as
/// <c>OutboundSendPolicy</c> and <c>SafetyGate.isFormSubmitButton</c> on the Mac.
/// </summary>
public static class SubmitPolicy
{
    private static readonly HashSet<string> HoldWords = new(StringComparer.Ordinal)
    {
        "not", "never", "without", "before", "until", "unless", "avoid", "hold", "wait", "cannot", "dont", "doesnt",
        "didnt", "cant", "couldnt", "wont", "wouldnt", "shouldnt", "isnt", "arent", "havent", "hasnt", "neednt"
    };

    /// <summary>What people call the thing they fill in, after "send the ...".</summary>
    private static readonly HashSet<string> FormNouns = new(StringComparer.Ordinal)
    {
        "form", "application", "request", "order", "booking", "registration", "entry", "response", "answers", "survey",
        "feedback", "report", "claim", "ticket", "enquiry", "inquiry", "quote", "review"
    };

    private static readonly string[] NothingToTakeBack = ["search", "find", "filter", "filters", "query", "login"];
    private static readonly string[] NothingToTakeBackTitles = ["search", "log in", "login", "sign in"];

    /// <summary>
    /// True when the user's command explicitly asks to submit what is being filled in on a page: "fill this in and
    /// submit it", "click submit", "send the form off". "Send Anna a message" is not about a form.
    /// </summary>
    public static bool CommandAsksToSubmit(string? command)
    {
        var words = Words((command ?? string.Empty).Replace("\u2019", "'").Replace("'", string.Empty), keepDigits: true);
        bool asked = false;
        for (int i = 0; i < words.Count; i++)
        {
            bool submits = words[i] is "submit" or "submits" or "submitting" ||
                           (words[i] == "send" && i + 1 < words.Count &&
                            (words[i + 1] is "it" or "this" or "that" or "off" ||
                             words.Skip(i + 1).Take(4).Any(FormNouns.Contains)));
            if (!submits) continue;
            if (IsHeldBack(words, i)) return false;
            asked = true;
        }
        return asked;
    }

    /// <summary>
    /// True when the user holds back the word at <paramref name="index"/>: "don't press submit", "stop before you submit
    /// it", "so I can submit it", "let me check, then submit". Getting this wrong only means Benson asks.
    /// </summary>
    private static bool IsHeldBack(List<string> words, int index)
    {
        int from = Math.Max(0, index - 5);
        var before = words.GetRange(from, index - from);
        if (before.Any(HoldWords.Contains)) return true;
        for (int i = 0; i + 1 < before.Count; i++)
            if (before[i] == "let" && before[i + 1] == "me") return true;
        if (before.TakeLast(2).Any(w => w is "i" or "ill" or "id" or "we" or "well")) return true;
        return before.Count >= 2 && before[^1] == "to" && before[^2] is ("ready" or "how" or "where" or "when");
    }

    /// <summary>
    /// A button that sends a form: "Submit", "Submit application", "Review and submit". Searching and signing in send
    /// nothing that needs taking back, and a link such as "How to submit a claim" only opens a page.
    /// </summary>
    public static bool IsFormSubmitButton(string lowLabel, string? windowTitle)
    {
        var words = Words(lowLabel, keepDigits: false);
        if (words.Count > 0 && words[^1] == "button") words.RemoveAt(words.Count - 1);
        if (words.Count == 0 || lowLabel.Length > 48 || (words[0] != "submit" && words[^1] != "submit")) return false;
        if (words.Any(NothingToTakeBack.Contains)) return false;
        string title = (windowTitle ?? string.Empty).ToLowerInvariant();
        return !NothingToTakeBackTitles.Any(phrase => SafetyGate.ContainsWholePhrase(phrase, title));
    }

    private static List<string> Words(string text, bool keepDigits)
    {
        var words = new List<string>();
        int start = -1;
        string low = text.ToLowerInvariant();
        for (int i = 0; i <= low.Length; i++)
        {
            bool inWord = i < low.Length && (char.IsLetter(low[i]) || (keepDigits && char.IsNumber(low[i])));
            if (inWord && start < 0) start = i;
            else if (!inWord && start >= 0) { words.Add(low[start..i]); start = -1; }
        }
        return words;
    }
}
