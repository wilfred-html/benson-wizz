using Benson.Core.Models;
using Benson.Core.Security;
using Benson.Windows.Native;
using Uia = System.Windows.Automation;

namespace Benson.Windows.Hands;

/// <summary>
/// Reads the address of the page in a browser's front window for <see cref="SensitiveSiteGuard"/>, through UI
/// Automation: the page document's value (Chromium browsers and Firefox expose the page's URL there), else the
/// address bar. Reads only the address, never the page.
/// </summary>
internal static class WindowsBrowserAddressReader
{
    private static readonly string[] AddressBarAutomationIds = ["urlbar-input", "addressEditBox", "view_1012", "view_1022"];

    private static readonly Uia.Condition AddressBarCondition = new Uia.AndCondition(
        new Uia.PropertyCondition(Uia.AutomationElement.ControlTypeProperty, Uia.ControlType.Edit),
        new Uia.OrCondition(
            [
                new Uia.PropertyCondition(Uia.AutomationElement.ClassNameProperty, "OmniboxViewViews"),
                .. AddressBarAutomationIds.Select(id => (Uia.Condition)new Uia.PropertyCondition(Uia.AutomationElement.AutomationIdProperty, id))
            ]));

    private static readonly Uia.Condition DocumentCondition =
        new Uia.PropertyCondition(Uia.AutomationElement.ControlTypeProperty, Uia.ControlType.Document);

    /// <summary>The front tab's address in browser <paramref name="app"/>, or unknown when UI Automation cannot tell.</summary>
    public static BrowserTabAddress Read(RunningAppInfo app)
    {
        try
        {
            IntPtr hwnd = WindowFor(app);
            if (hwnd == IntPtr.Zero) return BrowserTabAddress.Unknown;
            var root = Uia.AutomationElement.FromHandle(hwnd);
            if (root is null) return BrowserTabAddress.Unknown;

            // 1. The page itself: its document's value is the address actually shown.
            if (root.FindFirst(Uia.TreeScope.Descendants, DocumentCondition) is { } document &&
                ValueOf(document) is { } docValue &&
                docValue.Contains("://", StringComparison.Ordinal))
            {
                return new BrowserTabAddress(docValue, Known: true);
            }

            // 2. The address bar. While the person types in it, the text is not the page's address: a site typed
            //    there still hides the browser, anything else leaves it as it was.
            if (root.FindFirst(Uia.TreeScope.Descendants, AddressBarCondition) is { } bar && ValueOf(bar) is { } barValue)
            {
                bool typing = false;
                try { typing = bar.Current.HasKeyboardFocus; } catch { }
                return new BrowserTabAddress(barValue, Known: !typing);
            }
        }
        catch
        {
            // The window closed or UI Automation is busy: unknown, so a hidden browser stays hidden.
        }
        return BrowserTabAddress.Unknown;
    }

    private static IntPtr WindowFor(RunningAppInfo app)
    {
        IntPtr fg = Win32.GetForegroundWindow();
        if (fg != IntPtr.Zero)
        {
            var (fgPid, _, _) = WindowsAccessibilityEngine.ResolveEffectiveWindowProcess(fg);
            if (fgPid == app.Pid) return fg;
        }
        if (app.MainWindowHandle != IntPtr.Zero) return app.MainWindowHandle;
        return WindowsAccessibilityEngine.FindPrimaryWindowForPid(app.Pid);
    }

    private static string? ValueOf(Uia.AutomationElement element)
    {
        try
        {
            if (element.TryGetCurrentPattern(Uia.ValuePattern.Pattern, out var pattern) && pattern is Uia.ValuePattern value)
            {
                var text = (value.Current.Value ?? string.Empty).Trim();
                return text.Length is > 0 and <= 4096 ? text : null;
            }
        }
        catch
        {
        }
        return null;
    }
}
