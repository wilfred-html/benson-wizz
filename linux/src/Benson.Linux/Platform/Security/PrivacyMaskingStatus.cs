namespace Benson.Linux.Platform.Security;

/// <summary>
/// Whether Privacy Shield can mask everything it should in this session. Two things can stop it on Linux:
/// without tesseract it cannot find keys and card numbers shown on screen, and on Wayland apps do not learn
/// where windows are, so password-field masks can land in the wrong place. When either applies, one plain
/// line says what is missing and how to fix it: shown in Setup and Privacy, and logged once per session.
/// </summary>
internal sealed class PrivacyMaskingStatus
{
    private readonly Func<bool> _tesseractInstalled;
    private readonly bool _isWayland;
    private readonly string _installCommand;
    private int _logged;

    public PrivacyMaskingStatus(Func<bool> tesseractInstalled, bool isWayland, string? installCommand = null)
    {
        _tesseractInstalled = tesseractInstalled;
        _isWayland = isWayland;
        _installCommand = installCommand ?? TesseractInstallCommand(File.Exists);
    }

    /// <summary>The line for the current settings, or null when masking runs fully (or Privacy Shield is off).</summary>
    public string? Warning(bool privacyShieldEnabled) => Describe(privacyShieldEnabled, _tesseractInstalled(), _isWayland, _installCommand);

    /// <summary>Logs the line the first time it applies in this session; later calls do nothing.</summary>
    public void LogOnce(bool privacyShieldEnabled, Action<string> log)
    {
        if (Warning(privacyShieldEnabled) is not { } line) return;
        if (Interlocked.Exchange(ref _logged, 1) == 1) return;
        log($"Privacy Shield: {line}");
    }

    public static string? Describe(bool privacyShieldEnabled, bool tesseractInstalled, bool isWayland, string installCommand)
    {
        if (!privacyShieldEnabled) return null;
        if (!tesseractInstalled && isWayland)
            return $"Privacy Shield can't find keys or card numbers on screen, and on Wayland it may miss password fields. To fix both, install tesseract ({installCommand}) and pick an X11 session when you sign in.";
        if (!tesseractInstalled)
            return $"Privacy Shield can't find keys or card numbers on screen until tesseract is installed. To fix it, run: {installCommand}";
        if (isWayland)
            return "On Wayland, Privacy Shield may miss password fields in screenshots. For full masking, pick an X11 session (such as GNOME on Xorg) when you sign in.";
        return null;
    }

    /// <summary>The install command for this distribution's package manager.</summary>
    public static string TesseractInstallCommand(Func<string, bool> fileExists)
    {
        if (fileExists("/usr/bin/apt-get") || fileExists("/usr/bin/apt")) return "sudo apt install tesseract-ocr";
        if (fileExists("/usr/bin/dnf")) return "sudo dnf install tesseract";
        if (fileExists("/usr/bin/pacman")) return "sudo pacman -S tesseract tesseract-data-eng";
        if (fileExists("/usr/bin/zypper")) return "sudo zypper install tesseract-ocr";
        return "sudo apt install tesseract-ocr";
    }
}
