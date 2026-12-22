using Benson.Core.Models;
using Benson.Core.State;
using NUnit.Framework;
using static Benson.Core.State.BensonMark;

namespace Benson.Tests;

[TestFixture]
public sealed class BensonMarkTests
{
    [TestCase(JarvisPhase.Listening, false, false, false, Palette.Blue, Motion.Voice)]
    [TestCase(JarvisPhase.Thinking, false, false, false, Palette.Blue, Motion.Breathing)]
    [TestCase(JarvisPhase.Acting, false, false, false, Palette.Blue, Motion.Tapping)]
    [TestCase(JarvisPhase.Confirming, false, false, false, Palette.Amber, Motion.Pulsing)]
    [TestCase(JarvisPhase.Sleeping, false, false, false, Palette.Blue, Motion.Still)]
    [TestCase(JarvisPhase.Acting, false, false, true, Palette.Amber, Motion.Still)]
    [TestCase(JarvisPhase.Acting, true, false, false, Palette.Red, Motion.Breathing)]
    [TestCase(JarvisPhase.Acting, false, true, false, Palette.Red, Motion.Still)]
    public void EachStateHasItsLook(JarvisPhase phase, bool recording, bool error, bool paused, Palette palette, Motion motion) =>
        Assert.That(Look(phase, recording, error, paused), Is.EqualTo((palette, motion)));

    [Test]
    public void TheRingsGrowWithTheVoice()
    {
        var quiet = At(Motion.Voice, 0, 0);
        var loud = At(Motion.Voice, 0, 1);
        Assert.That(loud.Inner.Radius, Is.GreaterThan(quiet.Inner.Radius * 2));
        Assert.That(loud.Middle.Radius, Is.GreaterThan(quiet.Middle.Radius));
        Assert.That(loud.Outer.Radius, Is.GreaterThan(quiet.Outer.Radius));
        Assert.That(At(Motion.Voice, 9, float.NaN), Is.EqualTo(quiet));
        Assert.That(At(Motion.Voice, 9, 40), Is.EqualTo(loud));
    }

    /// <summary>Nothing jumps between two drawings, the rings never cross, and the pointer stays inside the circle.</summary>
    [Test]
    public void EveryMovementIsSmoothAndStaysInPlace([Values] Motion motion)
    {
        const double step = 1.0 / 120;
        var previous = At(motion, 0, 0.5);
        for (double t = step; t < 12; t += step)
        {
            var now = At(motion, t, 0.5);
            Assert.That(now.Outer.Radius, Is.GreaterThan(now.Middle.Radius));
            Assert.That(now.Middle.Radius, Is.GreaterThan(now.Inner.Radius));
            Assert.That(Math.Abs(now.Outer.Radius - previous.Outer.Radius), Is.LessThan(0.2));
            Assert.That(Math.Abs(now.Inner.Opacity - previous.Inner.Opacity), Is.LessThan(0.05));
            Assert.That(Math.Abs(now.PointerShift - previous.PointerShift), Is.LessThan(0.3));
            Assert.That(now.PointerShift, Is.InRange(-1.601, 1.401));
            Assert.That(now.PointerScale, Is.InRange(0.929, 1.001));
            previous = now;
        }
    }

    [Test]
    public void AStillMarkNeverChanges() => Assert.That(At(Motion.Still, 5, 1), Is.EqualTo(At(Motion.Still, 0)));
}
