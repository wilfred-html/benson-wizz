using System.Diagnostics;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Media;
using Avalonia.Threading;
using Benson.Core.State;

namespace Benson.Linux.UI;

/// <summary>
/// Draws <see cref="BensonMark"/>. Its timer runs only while the mark moves and is on screen, so a still mark
/// costs nothing.
/// </summary>
internal sealed class BensonMarkView : Control
{
    private static readonly Geometry Pointer = UiKit.Geo(BensonMark.PointerPath);
    private static readonly Pen PointerPen = new(Brushes.White, BensonMark.PointerOutline, lineJoin: PenLineJoin.Round);
    private static readonly Geometry Disc = new EllipseGeometry(new Rect(0, 0, BensonMark.Side, BensonMark.Side));

    private readonly DispatcherTimer _timer;
    private readonly Stopwatch _clock = new();
    private IBrush[] _brushes = PaletteBrushes(BensonMark.Palette.Blue);
    private BensonMark.Palette _palette = BensonMark.Palette.Blue;
    private BensonMark.Motion _motion = BensonMark.Motion.Still;
    private double _level;
    private double _targetLevel;
    private double _strength = 1;

    /// <summary>
    /// Below 1 the mark fades as one picture. <see cref="Visual.Opacity"/> would fade each ring by itself, so the
    /// rings would show through the pointer.
    /// </summary>
    public double Strength
    {
        get => _strength;
        set
        {
            if (value == _strength) return;
            _strength = value;
            InvalidateVisual();
        }
    }

    /// <summary>False when the desktop asks for less movement. Read once at startup.</summary>
    public static bool AnimationsAllowed { get; set; } = true;

    public BensonMarkView(double size)
    {
        Width = size;
        Height = size;
        IsHitTestVisible = false;
        _timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(33) };
        _timer.Tick += (_, _) =>
        {
            _level += (_targetLevel - _level) * 0.4;
            InvalidateVisual();
            UpdateTimer();
        };
    }

    /// <summary>Call this once the mark is on screen: a hidden mark does not start moving.</summary>
    public void Show(BensonMark.Palette palette, BensonMark.Motion motion)
    {
        if (palette != _palette || motion != _motion)
        {
            if (palette != _palette) _brushes = PaletteBrushes(palette);
            _palette = palette;
            _motion = motion;
            _clock.Restart();
            InvalidateVisual();
        }
        UpdateTimer();
    }

    /// <summary>The voice level from 0 to 1, about 20 times a second. Only a listening mark follows it.</summary>
    public void SetLevel(double level)
    {
        _targetLevel = double.IsFinite(level) ? Math.Clamp(level, 0, 1) : 0;
        UpdateTimer();
    }

    private void UpdateTimer() =>
        _timer.IsEnabled = AnimationsAllowed && IsEffectivelyVisible && _motion switch
        {
            BensonMark.Motion.Still => false,
            BensonMark.Motion.Voice => Math.Abs(_targetLevel - _level) > 0.005,
            _ => true
        };

    public override void Render(DrawingContext context)
    {
        var frame = BensonMark.At(AnimationsAllowed ? _motion : BensonMark.Motion.Still, _clock.Elapsed.TotalSeconds, _level);
        var tip = new Point(BensonMark.Tip, BensonMark.Tip);

        using var scaled = context.PushTransform(Matrix.CreateScale(Bounds.Width / BensonMark.Side, Bounds.Height / BensonMark.Side));
        using var faded = _strength < 1
            ? context.PushOpacityMask(new SolidColorBrush(Colors.White, _strength), new Rect(0, 0, BensonMark.Side, BensonMark.Side))
            : default;
        using var clipped = context.PushGeometryClip(Disc);
        context.DrawGeometry(_brushes[0], null, Disc);
        DrawRing(_brushes[1], frame.Outer);
        DrawRing(_brushes[2], frame.Middle);
        DrawRing(_brushes[3], frame.Inner);
        var aroundTip = Matrix.CreateTranslation(-tip.X, -tip.Y)
            * Matrix.CreateScale(frame.PointerScale, frame.PointerScale)
            * Matrix.CreateTranslation(tip.X + frame.PointerShift, tip.Y + frame.PointerShift);
        using var moved = context.PushTransform(aroundTip);
        context.DrawGeometry(Brushes.White, PointerPen, Pointer);

        void DrawRing(IBrush brush, BensonMark.Ring ring)
        {
            using var fadedRing = context.PushOpacity(ring.Opacity);
            context.DrawEllipse(brush, null, tip, ring.Radius, ring.Radius);
        }
    }

    private static IBrush[] PaletteBrushes(BensonMark.Palette palette) => BensonMark.Colors(palette).Select(UiKit.Hex).ToArray();
}
