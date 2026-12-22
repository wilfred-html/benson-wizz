using Benson.Core.Models;

namespace Benson.Core.Security;

/// <summary>Why a site is hidden.</summary>
public enum SensitiveSiteMatch
{
    /// <summary>A bank, payment or password manager site from the built-in list.</summary>
    BuiltIn,
    /// <summary>A site the user added to the Hidden apps and sites list.</summary>
    HiddenByUser
}

/// <summary>
/// Bank, payment and password manager sites, and the sites the user hides. Pure, so it can be tested; the same
/// rules as the macOS app.
///
/// The built-in hosts come from <c>resources/Shared/privacy-apps.json</c> (<c>sensitiveSites</c>). The user's
/// Hidden apps and sites list in Privacy &amp; Safety is one list: an entry that looks like a host name is a site,
/// anything else names an app.
/// </summary>
public static class SensitiveSites
{
    public const string BuiltInRefusal = "Benson doesn't work on bank or password manager sites.";
    public const string HiddenByUserRefusal = "Benson doesn't work on sites you hide in Privacy & Safety.";

    /// <summary>Built-in hosts, lowercase.</summary>
    public static IReadOnlyList<string> BuiltIn => PrivacyAppList.Active.SensitiveSites;

    /// <summary>The line Benson says or shows instead of looking at or acting on a hidden site.</summary>
    public static string Refusal(SensitiveSiteMatch match) =>
        match == SensitiveSiteMatch.HiddenByUser ? HiddenByUserRefusal : BuiltInRefusal;

    /// <summary>
    /// Lowercase host name without a trailing dot or a leading "www.", or null when <paramref name="raw"/> is not a
    /// plain host name with at least two labels.
    /// </summary>
    public static string? NormalizedHost(string? raw)
    {
        var host = (raw ?? string.Empty).Trim().ToLowerInvariant();
        while (host.EndsWith('.')) host = host[..^1];
        if (host.StartsWith("*.", StringComparison.Ordinal)) host = host[2..];
        while (host.StartsWith('.')) host = host[1..];
        if (host.StartsWith("www.", StringComparison.Ordinal) && host[4..].Contains('.')) host = host[4..];
        if (host.Length == 0 || host.Length > 253 || !host.Contains('.')) return null;
        foreach (char c in host)
        {
            if (!(c is >= 'a' and <= 'z' || c is >= '0' and <= '9' || c is '.' or '-')) return null;
        }
        var labels = host.Split('.');
        if (labels.Length < 2) return null;
        foreach (var label in labels)
        {
            if (label.Length == 0 || label.Length > 63 || label.StartsWith('-') || label.EndsWith('-')) return null;
        }
        return host;
    }

    /// <summary>The host of a web page address (http or https only), normalized.</summary>
    public static string? HostOfUrl(string? raw)
    {
        var trimmed = (raw ?? string.Empty).Trim();
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri)) return null;
        if (uri.Scheme is not ("http" or "https") || string.IsNullOrEmpty(uri.Host)) return null;
        return NormalizedHost(uri.Host);
    }

    /// <summary>
    /// The host of what a browser shows as the page address: a full address, or the short form an address bar
    /// shows ("online.chase.com/login", "chase.com"). A browser page with no web host (a new tab, settings), a
    /// search being typed, or an empty bar gives null.
    /// </summary>
    public static string? HostOfAddress(string? raw)
    {
        var trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0) return null;
        if (trimmed.Contains("://", StringComparison.Ordinal)) return HostOfUrl(trimmed);
        if (trimmed.Any(char.IsWhiteSpace)) return null;
        var lower = trimmed.ToLowerInvariant();
        if (lower.StartsWith("about:", StringComparison.Ordinal) || lower.StartsWith("chrome:", StringComparison.Ordinal) ||
            lower.StartsWith("edge:", StringComparison.Ordinal) || lower.StartsWith("brave:", StringComparison.Ordinal) ||
            lower.StartsWith("view-source:", StringComparison.Ordinal))
            return null;
        return HostOfUrl("https://" + trimmed);
    }

    /// <summary>
    /// True when <paramref name="host"/> is <paramref name="site"/> or one of its subdomains ("online.chase.com" is on
    /// "chase.com", "notchase.com" is not).
    /// </summary>
    public static bool HostIsOn(string? host, string? site)
    {
        if (NormalizedHost(host) is not { } h || NormalizedHost(site) is not { } s) return false;
        return h == s || h.EndsWith("." + s, StringComparison.Ordinal);
    }

    /// <summary>Top-level labels common enough to tell "app.nordpass.com" (a site) from "me.proton.pass" (an app ID).</summary>
    private static readonly HashSet<string> CommonTopLevelLabels = new(StringComparer.Ordinal)
    {
        "com", "org", "net", "io", "app", "dev", "co", "uk", "de", "fr", "jp", "eu", "ai", "me", "ch", "in", "us",
        "ca", "au", "nl", "es", "it", "se", "no", "dk", "fi", "be", "at", "pl", "ru", "br", "mx", "ie", "nz", "sg",
        "hk", "kr", "cn", "tw", "sa", "ae", "il", "tr", "za", "ar", "cl", "pt", "gr", "cz", "hu", "ro", "sbi",
        "gov", "edu", "info", "biz", "tv", "so", "sh", "gg", "ly", "to", "xyz", "online", "site", "store", "tech",
        "cloud", "page", "live", "news", "fm", "bank", "finance", "money", "pay"
    };

    /// <summary>File types that name a program, not a site ("notepad.exe"); none is a top-level domain.</summary>
    private static readonly HashSet<string> ProgramFileTypes = new(StringComparer.Ordinal)
    {
        "exe", "dll", "bat", "cmd", "msi", "msc", "lnk", "scr", "cpl", "sys", "appx", "msix", "desktop", "appimage"
    };

    /// <summary>
    /// A hidden-list entry as a site host, or null when the entry names an app. "mybank.com", "online.mybank.com"
    /// and "https://online.mybank.com/login" are sites; "1Password", "Keychain Access", "notepad.exe" and app IDs
    /// such as "org.keepassxc.KeePassXC" are not. An entry with a dot whose last label is two or more letters is a
    /// site, unless it reads as an app ID or a program file.
    /// </summary>
    public static string? SiteHostFromEntry(string? raw)
    {
        var trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0) return null;
        var lower = trimmed.ToLowerInvariant();
        if (lower.StartsWith("http://", StringComparison.Ordinal) || lower.StartsWith("https://", StringComparison.Ordinal))
            return HostOfUrl(trimmed);
        if (trimmed.Any(char.IsWhiteSpace)) return null;
        // "mybank.com/login" or "mybank.com:443" keep only the host.
        int cut = lower.IndexOfAny(['/', '?', '#']);
        var beforePath = cut >= 0 ? lower[..cut] : lower;
        int colon = beforePath.IndexOf(':');
        var hostPart = colon >= 0 ? beforePath[..colon] : beforePath;
        if (NormalizedHost(hostPart) is not { } host) return null;
        var labels = host.Split('.');
        var first = labels[0];
        var last = labels[^1];
        if (last.Length < 2 || !last.All(char.IsAsciiLetter)) return null;
        if (ProgramFileTypes.Contains(last)) return null;
        // A reverse-DNS app ID starts with a top-level label and ends with an app's name.
        if (CommonTopLevelLabels.Contains(first) && !CommonTopLevelLabels.Contains(last)) return null;
        return host;
    }

    /// <summary>
    /// What an entry typed into the hidden list is stored as: an address becomes its host
    /// ("https://www.mybank.com/login" becomes "mybank.com"); an app name stays as typed (without commas, which
    /// separate entries).
    /// </summary>
    public static string StoredEntry(string? raw)
    {
        var trimmed = (raw ?? string.Empty).Replace(',', ' ').Trim();
        return SiteHostFromEntry(trimmed) ?? trimmed;
    }

    /// <summary>The sites in the user's hidden list, normalized and without repeats.</summary>
    public static IReadOnlyList<string> UserSites(IEnumerable<string>? entries)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var output = new List<string>();
        foreach (var entry in entries ?? [])
        {
            if (SiteHostFromEntry(entry) is { } host && seen.Add(host)) output.Add(host);
        }
        return output;
    }

    /// <summary>The entries of a comma separated hidden list, trimmed, without empty ones.</summary>
    public static IReadOnlyList<string> SplitEntries(string? csv) =>
        (csv ?? string.Empty).Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

    /// <summary>
    /// Why <paramref name="host"/> is hidden, or null when it is not. The user's own entries win over the built-in
    /// list, so the line Benson says names the reason the user knows about.
    /// </summary>
    public static SensitiveSiteMatch? Match(string? host, IReadOnlyList<string> userSites, IReadOnlyList<string>? builtIn = null)
    {
        if (NormalizedHost(host) is not { } h) return null;
        if (userSites.Any(site => HostIsOn(h, site))) return SensitiveSiteMatch.HiddenByUser;
        if ((builtIn ?? BuiltIn).Any(site => HostIsOn(h, site))) return SensitiveSiteMatch.BuiltIn;
        return null;
    }
}

/// <summary>What a browser's front tab shows, as far as Benson could read it.</summary>
/// <param name="Address">The page address (a full URL or what the address bar shows), or null.</param>
/// <param name="Known">False when the address could not be read at all.</param>
public readonly record struct BrowserTabAddress(string? Address, bool Known)
{
    public static BrowserTabAddress Unknown => new(null, false);
}

/// <summary>
/// Which browsers are hidden right now because the tab in their front window shows a sensitive site. While one is,
/// Privacy Shield treats that browser like a hidden app: <see cref="PrivacyAppPolicy.IsPrivacyBlocked"/> asks this
/// guard, so its windows are left out of screenshots, its controls are not read and nothing in it is clicked or
/// typed into. A command given while it is in front gets a short line instead (<see cref="RefusalForFrontmostApp"/>).
///
/// The platform says how to read the address (<see cref="Configure"/>) and calls <see cref="Refresh"/> when a
/// browser comes to the front and about once a second while Benson is awake or working.
/// </summary>
public sealed class SensitiveSiteGuard
{
    public static SensitiveSiteGuard Shared { get; } = new();

    /// <summary>A browser hidden because of the site in front.</summary>
    public sealed record HiddenBrowser(int Pid, string AppName, string ProcessName, SensitiveSiteMatch Match);

    private readonly object _lock = new();
    private readonly object _refreshLock = new();
    private Dictionary<int, HiddenBrowser> _hidden = [];
    private IReadOnlyList<string> _userSites = [];
    private readonly Dictionary<int, long> _checkedAtMs = [];
    private long _generation;
    private Func<RunningAppInfo>? _frontmost;
    private Func<RunningAppInfo, BrowserTabAddress>? _readAddress;
    private Func<int, bool>? _isRunning;

    /// <summary>Raised after a browser is hidden or shown again (on the thread that refreshed).</summary>
    public event Action<HiddenBrowser, bool>? HiddenChanged;

    /// <summary>
    /// Tells the guard how to find the frontmost app, read a browser's front tab and check that a process still
    /// runs. Without it the guard hides nothing on its own.
    /// </summary>
    public void Configure(Func<RunningAppInfo> frontmost, Func<RunningAppInfo, BrowserTabAddress> readAddress, Func<int, bool>? isRunning = null)
    {
        lock (_lock)
        {
            _frontmost = frontmost;
            _readAddress = readAddress;
            _isRunning = isRunning;
        }
    }

    public bool IsConfigured
    {
        get { lock (_lock) return _frontmost is not null && _readAddress is not null; }
    }

    // MARK: - Reads (any thread)

    /// <summary>Changes whenever a browser is hidden or shown again.</summary>
    public long Generation => Interlocked.Read(ref _generation);

    public IReadOnlyList<HiddenBrowser> HiddenBrowsers
    {
        get { lock (_lock) return [.. _hidden.Values]; }
    }

    public IReadOnlyList<string> UserSites
    {
        get { lock (_lock) return _userSites; }
    }

    /// <summary>True when the app named <paramref name="appName"/> or the process <paramref name="processName"/> is a browser hidden for its site.</summary>
    public bool IsHiding(string? appName, string? processName)
    {
        HiddenBrowser[] hidden;
        lock (_lock)
        {
            if (_hidden.Count == 0) return false;
            hidden = [.. _hidden.Values];
        }
        var name = PrivacyAppPolicy.NormalizeProcessName(appName);
        var proc = PrivacyAppPolicy.NormalizeProcessName(processName);
        foreach (var browser in hidden)
        {
            var ownProc = PrivacyAppPolicy.NormalizeProcessName(browser.ProcessName);
            var ownName = PrivacyAppPolicy.NormalizeProcessName(browser.AppName);
            if (proc.Length > 0 && ownProc.Length > 0 && proc == ownProc) return true;
            if (name.Length > 0 && ((ownName.Length > 0 && name == ownName) || (ownProc.Length > 0 && name == ownProc))) return true;
        }
        return false;
    }

    /// <summary>Why browser <paramref name="pid"/> is hidden, or null when it is not.</summary>
    public SensitiveSiteMatch? HiddenMatch(int pid)
    {
        lock (_lock) return _hidden.TryGetValue(pid, out var b) ? b.Match : null;
    }

    // MARK: - The user's sites

    /// <summary>Takes the sites from the user's hidden list. Returns true when they changed.</summary>
    public bool UpdateUserEntries(IEnumerable<string> entries)
    {
        var sites = SensitiveSites.UserSites(entries);
        lock (_lock)
        {
            if (_userSites.SequenceEqual(sites)) return false;
            _userSites = sites;
            // Every browser is checked again against the new list.
            _checkedAtMs.Clear();
            return true;
        }
    }

    // MARK: - Checks

    /// <summary>
    /// Records what the front tab of browser <paramref name="app"/> shows. An address that could not be read leaves a
    /// hidden browser hidden: it may still show the site. Returns true when the browser was hidden or shown again.
    /// </summary>
    public bool Report(RunningAppInfo app, BrowserTabAddress address)
    {
        if (app.Pid <= 0) return false;
        IReadOnlyList<string> userSites;
        lock (_lock) userSites = _userSites;
        var host = SensitiveSites.HostOfAddress(address.Address);
        var match = host is null ? null : SensitiveSites.Match(host, userSites);
        HiddenBrowser? added = null;
        HiddenBrowser? removed = null;
        lock (_lock)
        {
            _checkedAtMs[app.Pid] = Environment.TickCount64;
            if (match is { } m)
            {
                var browser = new HiddenBrowser(app.Pid, app.AppName ?? string.Empty, app.ProcessName ?? string.Empty, m);
                if (!_hidden.TryGetValue(app.Pid, out var existing) || existing != browser)
                {
                    if (existing is null) added = browser;
                    _hidden = new Dictionary<int, HiddenBrowser>(_hidden) { [app.Pid] = browser };
                    Interlocked.Increment(ref _generation);
                }
            }
            else if (address.Known && _hidden.TryGetValue(app.Pid, out var gone))
            {
                var next = new Dictionary<int, HiddenBrowser>(_hidden);
                next.Remove(app.Pid);
                _hidden = next;
                removed = gone;
                Interlocked.Increment(ref _generation);
            }
        }
        if (added is not null) HiddenChanged?.Invoke(added, true);
        if (removed is not null) HiddenChanged?.Invoke(removed, false);
        return added is not null || removed is not null;
    }

    /// <summary>Forgets a browser that quit.</summary>
    public void Forget(int pid)
    {
        HiddenBrowser? removed = null;
        lock (_lock)
        {
            _checkedAtMs.Remove(pid);
            if (_hidden.TryGetValue(pid, out var gone))
            {
                var next = new Dictionary<int, HiddenBrowser>(_hidden);
                next.Remove(pid);
                _hidden = next;
                removed = gone;
                Interlocked.Increment(ref _generation);
            }
        }
        if (removed is not null) HiddenChanged?.Invoke(removed, false);
    }

    /// <summary>True when <paramref name="app"/> is a browser Benson knows.</summary>
    public static bool IsBrowser(RunningAppInfo app) =>
        app.Pid > 0 && app.Pid != Environment.ProcessId &&
        (SafetyGate.IsBrowserApp(app.ProcessName) || SafetyGate.IsBrowserApp(app.AppName));

    /// <summary>
    /// Checks the front tab of the frontmost browser and of every browser already hidden. A call while another check
    /// runs is skipped (one check at a time).
    /// </summary>
    public void Refresh() => RefreshCore(waitMs: 0);

    private bool IsStale(int pid, int maxAgeMs)
    {
        lock (_lock)
            return maxAgeMs <= 0 || !_checkedAtMs.TryGetValue(pid, out long at) || Environment.TickCount64 - at > maxAgeMs;
    }

    private void RefreshCore(int waitMs)
    {
        Func<RunningAppInfo>? frontmost;
        Func<RunningAppInfo, BrowserTabAddress>? readAddress;
        Func<int, bool>? isRunning;
        lock (_lock)
        {
            frontmost = _frontmost;
            readAddress = _readAddress;
            isRunning = _isRunning;
        }
        if (frontmost is null || readAddress is null) return;
        // A check already under way may have read the tab before it changed: wait for it, then check again.
        if (!Monitor.TryEnter(_refreshLock, waitMs)) return;
        try
        {
            var candidates = new List<RunningAppInfo>(2);
            RunningAppInfo? front = null;
            try { front = frontmost(); } catch { }
            if (front is not null && IsBrowser(front)) candidates.Add(front);
            foreach (var hidden in HiddenBrowsers)
            {
                if (candidates.Any(c => c.Pid == hidden.Pid)) continue;
                bool alive = true;
                try { alive = isRunning?.Invoke(hidden.Pid) ?? true; } catch { }
                if (!alive) { Forget(hidden.Pid); continue; }
                candidates.Add(new RunningAppInfo(hidden.Pid, hidden.AppName, hidden.ProcessName));
            }
            foreach (var app in candidates)
            {
                BrowserTabAddress address;
                try { address = readAddress(app); }
                catch { address = BrowserTabAddress.Unknown; }
                Report(app, address);
            }
        }
        finally
        {
            Monitor.Exit(_refreshLock);
        }
    }

    /// <summary>
    /// The line to show instead of running a command while a hidden site is in the front browser tab, or null.
    /// Checks the tab first unless it was checked in the last <paramref name="maxAgeMs"/> milliseconds, waiting for a
    /// check already under way.
    /// </summary>
    public string? RefusalForFrontmostApp(int maxAgeMs = 750)
    {
        Func<RunningAppInfo>? frontmost;
        lock (_lock) frontmost = _frontmost;
        if (frontmost is null) return null;
        RunningAppInfo front;
        try { front = frontmost(); }
        catch { return null; }
        if (!IsBrowser(front)) return null;
        if (IsStale(front.Pid, maxAgeMs)) RefreshCore(waitMs: 1500);
        return HiddenMatch(front.Pid) is { } match ? SensitiveSites.Refusal(match) : null;
    }
}
