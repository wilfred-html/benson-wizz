using Benson.Core.Brain;
using Benson.Core.Models;
using NUnit.Framework;

namespace Benson.Tests;

/// <summary>Spending limits, shared by the Windows and Linux apps: a per-command check-in and a daily limit.</summary>
[TestFixture]
public sealed class SpendingGuardTests
{
    [Test]
    public void CommandCheckpoint_AsksThenDoubles()
    {
        double limit = SpendingGuard.DefaultDailyLimitUsd;
        Assert.That(SpendingGuard.Evaluate(0.10, 0.25, 0.10, limit).Kind, Is.EqualTo(SpendingGuard.DecisionKind.Proceed));
        var ask = SpendingGuard.Evaluate(0.27, 0.25, 0.40, limit);
        Assert.That(ask.Kind, Is.EqualTo(SpendingGuard.DecisionKind.AskToContinue));
        Assert.That(ask.SpentUsd, Is.EqualTo(0.27).Within(1e-9));
        double next = SpendingGuard.NextCheckpoint(0.25, 0.27);
        Assert.That(next, Is.EqualTo(0.54).Within(1e-9));
        Assert.That(SpendingGuard.Evaluate(0.40, next, 0.6, limit).Kind, Is.EqualTo(SpendingGuard.DecisionKind.Proceed));
    }

    [Test]
    public void DailyLimit_StopsBeforeTheNextModelCall()
    {
        var stop = SpendingGuard.Evaluate(0, 0.25, 5.0, 5.0);
        Assert.That(stop.Kind, Is.EqualTo(SpendingGuard.DecisionKind.StopForDailyLimit));
        Assert.That(stop.LimitUsd, Is.EqualTo(5.0));
        Assert.That(SpendingGuard.Evaluate(0.30, 0.25, 7.0, 5.0).Kind, Is.EqualTo(SpendingGuard.DecisionKind.StopForDailyLimit), "the daily limit wins");
        Assert.That(SpendingGuard.IsOverDailyLimit(4.99, 5.0), Is.False);
    }

    [Test]
    public void Defaults_SitFarAboveNormalUse_AndBadValuesFallBack()
    {
        Assert.That(SpendingGuard.DefaultDailyLimitUsd, Is.GreaterThan(0.57 * 5), "a month of everyday use costs well under a dollar");
        Assert.That(SpendingGuard.DailyLimitChoicesUsd, Does.Contain(SpendingGuard.DefaultDailyLimitUsd));
        Assert.That(SpendingGuard.SanitizedDailyLimit(-1), Is.EqualTo(SpendingGuard.DefaultDailyLimitUsd));
        Assert.That(SpendingGuard.SanitizedDailyLimit(double.NaN), Is.EqualTo(SpendingGuard.DefaultDailyLimitUsd));
        Assert.That(SpendingGuard.SanitizedDailyLimit(20), Is.EqualTo(20));

        var settings = new AppSettings();
        Assert.That(settings.DailySpendLimitUsd, Is.EqualTo(SpendingGuard.DefaultDailyLimitUsd));
        settings.DailySpendLimitUsd = 20;
        var back = System.Text.Json.JsonSerializer.Deserialize<AppSettings>(System.Text.Json.JsonSerializer.Serialize(settings));
        Assert.That(back?.DailySpendLimitUsd, Is.EqualTo(20));
    }

    [Test]
    public void Words_AreShort_AndSayHowToRaiseTheLimit()
    {
        Assert.That(SpendingGuard.CheckpointQuestion(0.25), Is.EqualTo("This has cost $0.25 so far. Keep going?"));
        Assert.That(SpendingGuard.FormatUsd(5), Is.EqualTo("$5.00"));
        Assert.That(SpendingGuard.FormatUsd(20), Is.EqualTo("$20"));
        string reply = SpendingGuard.DailyLimitReply(5);
        Assert.That(reply, Does.Contain("$5.00"));
        Assert.That(reply, Does.Contain("Daily spending limit in Settings"));
        foreach (var text in new[] { reply, SpendingGuard.CheckpointSpokenPrompt(0.5), SpendingGuard.StoppedAtCheckpointReply(0.5) })
            Assert.That(text, Does.Not.Contain("\u2014"), "no em dashes in UI text");
    }

    [Test]
    public void TodaysSpend_ComesFromTheDailyLedger()
    {
        var today = DateTimeOffset.Now;
        var buckets = RollingUsageLedger.Record([], 10, 0, 1, 0.40, today.AddDays(-1));
        buckets = RollingUsageLedger.Record(buckets, 10, 0, 1, 0.15, today);
        buckets = RollingUsageLedger.Record(buckets, 10, 0, 1, 0.05, today);
        Assert.That(RollingUsageLedger.SpendOnDay(RollingUsageLedger.DayKey(today), buckets), Is.EqualTo(0.20).Within(1e-9));
        Assert.That(RollingUsageLedger.SpendOnDay("1999-01-01", buckets), Is.EqualTo(0));
    }
}
