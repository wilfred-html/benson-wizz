namespace Benson.Core.Browser;

/// <summary>
/// Finds the debugging port a Chromium browser was started with, from the <c>DevToolsActivePort</c> file it writes
/// in its profile folder (first line: the port). Falls back to 9222, the usual <c>--remote-debugging-port</c>. The
/// Linux app uses it instead of a port setting; the same rule as the macOS app.
/// </summary>
public static class CdpPortDiscovery
{
    public const int DefaultPort = 9222;

    private static readonly object CacheLock = new();
    private static (int Port, long AtMs)? _cache;

    /// <summary>Profile folders, relative to the user's config folder (Linux) or local app data (Windows).</summary>
    public static IReadOnlyList<string> ProfileFolders()
    {
        if (OperatingSystem.IsWindows())
        {
            return
            [
                @"Google\Chrome\User Data", @"Google\Chrome Beta\User Data", @"Google\Chrome SxS\User Data",
                @"Microsoft\Edge\User Data", @"Microsoft\Edge Beta\User Data", @"BraveSoftware\Brave-Browser\User Data",
                @"Vivaldi\User Data", @"Chromium\User Data"
            ];
        }
        return
        [
            "google-chrome", "google-chrome-beta", "google-chrome-unstable", "chromium", "BraveSoftware/Brave-Browser",
            "microsoft-edge", "microsoft-edge-beta", "vivaldi"
        ];
    }

    /// <summary>Folders that hold the profile folders: ~/.config (and Flatpak or Snap homes) on Linux, local app data on Windows.</summary>
    public static IReadOnlyList<string> SupportFolders()
    {
        var folders = new List<string>();
        try
        {
            if (OperatingSystem.IsWindows())
            {
                var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                if (!string.IsNullOrEmpty(local)) folders.Add(local);
            }
            else
            {
                var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                var config = Environment.GetEnvironmentVariable("XDG_CONFIG_HOME");
                folders.Add(!string.IsNullOrWhiteSpace(config) ? config : Path.Combine(home, ".config"));
                folders.Add(Path.Combine(home, ".var", "app", "com.google.Chrome", "config"));
                folders.Add(Path.Combine(home, ".var", "app", "org.chromium.Chromium", "config"));
                folders.Add(Path.Combine(home, ".var", "app", "com.brave.Browser", "config"));
                folders.Add(Path.Combine(home, ".var", "app", "com.microsoft.Edge", "config"));
                folders.Add(Path.Combine(home, "snap", "chromium", "common"));
            }
        }
        catch
        {
        }
        return folders;
    }

    /// <summary>The port in use, read at most every few seconds.</summary>
    public static int Port()
    {
        long now = Environment.TickCount64;
        lock (CacheLock)
        {
            if (_cache is { } c && now - c.AtMs < 5_000) return c.Port;
        }
        int found = Discover(SupportFolders(), ProfileFolders()) ?? DefaultPort;
        lock (CacheLock) _cache = (found, now);
        return found;
    }

    /// <summary>The port in the most recently written <c>DevToolsActivePort</c> under the given folders, or null.</summary>
    public static int? Discover(IEnumerable<string> supportFolders, IEnumerable<string> profileFolders)
    {
        (int Port, DateTime Modified)? best = null;
        var profiles = profileFolders.ToList();
        foreach (var support in supportFolders)
        {
            foreach (var profile in profiles)
            {
                try
                {
                    var file = Path.Combine(support, profile, "DevToolsActivePort");
                    var info = new FileInfo(file);
                    if (!info.Exists || info.Length > 4096) continue;
                    if (Parse(File.ReadAllText(file)) is not { } port) continue;
                    if (best is null || info.LastWriteTimeUtc > best.Value.Modified)
                        best = (port, info.LastWriteTimeUtc);
                }
                catch
                {
                    // Unreadable profile: try the next one.
                }
            }
        }
        return best?.Port;
    }

    /// <summary>The port on the first line of a <c>DevToolsActivePort</c> file, when it is a usable local port.</summary>
    public static int? Parse(string? text)
    {
        var first = (text ?? string.Empty).Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries).FirstOrDefault();
        return int.TryParse(first?.Trim(), out int port) && port is >= 1024 and <= 65535 ? port : null;
    }
}
