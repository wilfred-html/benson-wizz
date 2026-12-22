using Benson.Core.Models;

namespace Benson.Core.State;

/// <summary>
/// Benson's mark: flat rings spreading from the tip of a white pointer, cut to a circle. The same drawing as the
/// app icon and the Mac bar. The shape, the colors and the movement live here, so Windows and Linux only draw them.
/// </summary>
public static class BensonMark
{
    public enum Palette
    {
        /// <summary>Resting, listening, thinking and working.</summary>
        Blue,
        /// <summary>Waiting for the user, or paused.</summary>
        Amber,
        /// <summary>An error, or a screen recording.</summary>
        Red,
        /// <summary>The microphone is off.</summary>
        Gray
    }

    public enum Motion
    {
        Still,
        /// <summary>The rings grow with the voice.</summary>
        Voice,
        /// <summary>The rings grow and shrink slowly.</summary>
        Breathing,
        /// <summary>The pointer makes a small tap.</summary>
        Tapping,
        /// <summary>The rings fade in and out gently.</summary>
        Pulsing
    }

    public readonly record struct Ring(double Radius, double Opacity);

    /// <summary>One moment of the mark. The pointer moves by the same distance right and down, and shrinks towards its tip.</summary>
    public readonly record struct Frame(Ring Outer, Ring Middle, Ring Inner, double PointerShift, double PointerScale);

    /// <summary>The drawing is laid out on a square this wide, with the pointer's tip at (<see cref="Tip"/>, <see cref="Tip"/>).</summary>
    public const double Side = 26;
    public const double Tip = 8.6;
    /// <summary>Filled and outlined in white, with round corners.</summary>
    public const string PointerPath = "M 8.6,8.6 L 20.2,12.776 L 15.038,15.038 L 12.776,20.2 Z";
    public const double PointerOutline = 1.5;

    /// <summary>The disc, then the rings from the outside in.</summary>
    public static IReadOnlyList<string> Colors(Palette palette) => palette switch
    {
        Palette.Amber => ["#D97400", "#F58F0A", "#FFA62B", "#FFC05C"],
        Palette.Red => ["#8C1710", "#C42C20", "#EE4D3E", "#FF8D80"],
        Palette.Gray => ["#34373E", "#4B4F58", "#6A6F7A", "#8F949F"],
        _ => ["#0552D6", "#0F74F5", "#3A9BFF", "#7CC2FF"]
    };

    /// <summary>What the working bar shows for each state.</summary>
    public static (Palette Palette, Motion Motion) Look(JarvisPhase phase, bool isRecording, bool isError, bool isPaused)
    {
        if (isError) return (Palette.Red, Motion.Still);
        if (isRecording) return (Palette.Red, Motion.Breathing);
        if (isPaused) return (Palette.Amber, Motion.Still);
        return phase switch
        {
            JarvisPhase.Listening => (Palette.Blue, Motion.Voice),
            JarvisPhase.Thinking => (Palette.Blue, Motion.Breathing),
            JarvisPhase.Acting => (Palette.Blue, Motion.Tapping),
            JarvisPhase.Confirming => (Palette.Amber, Motion.Pulsing),
            _ => (Palette.Blue, Motion.Still)
        };
    }

    /// <param name="seconds">Time since the movement started.</param>
    /// <param name="level">The voice level from 0 to 1. Only <see cref="Motion.Voice"/> uses it.</param>
    public static Frame At(Motion motion, double seconds, double level = 0)
    {
        double v = double.IsFinite(level) ? Math.Clamp(level, 0, 1) : 0;
        switch (motion)
        {
            case Motion.Voice:
                return Rings(0.88 + v * 0.22, 0.78 + v * 0.42, 0.65 + v * 0.75);
            case Motion.Breathing:
                double Size(double ahead) => 0.76 + 0.40 * BackAndForth(seconds + ahead, 1.5);
                return Rings(Size(0.8), Size(0.4), Size(0));
            case Motion.Pulsing:
                double Fade(double ahead) => 0.35 + 0.65 * BackAndForth(seconds + ahead, 1.3);
                var still = Rings(1, 1, 1);
                return still with
                {
                    Outer = still.Outer with { Opacity = Fade(0.6) },
                    Middle = still.Middle with { Opacity = Fade(0.3) },
                    Inner = still.Inner with { Opacity = Fade(0) }
                };
            case Motion.Tapping:
                double t = seconds / 1.7 % 1;
                return Rings(1, 1, 1) with
                {
                    PointerShift = t < 0.58 ? 1.4 * Ease(t, 0.46, 0.58)
                        : t < 0.68 ? 1.4 - 3.0 * Ease(t, 0.58, 0.68)
                        : -1.6 * (1 - Ease(t, 0.68, 0.80)),
                    PointerScale = 1 - 0.07 * (t < 0.68 ? Ease(t, 0.58, 0.68) : 1 - Ease(t, 0.68, 0.80))
                };
            default:
                return Rings(1, 1, 1);
        }
    }

    private static Frame Rings(double outer, double middle, double inner) =>
        new(new Ring(17.5 * outer, 1), new Ring(12 * middle, 1), new Ring(7 * inner, 1), 0, 1);

    /// <summary>From 0 to 1 and back, slowing down at both ends.</summary>
    private static double BackAndForth(double seconds, double oneWay) => (1 - Math.Cos(Math.PI * seconds / oneWay)) / 2;

    private static double Ease(double t, double from, double to)
    {
        double x = Math.Clamp((t - from) / (to - from), 0, 1);
        return x * x * (3 - 2 * x);
    }
}
