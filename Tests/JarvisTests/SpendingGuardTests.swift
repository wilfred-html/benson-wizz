import Foundation
import XCTest
@testable import JarvisCore

/// Spending limits: an automatic per-command check-in and a daily limit, paid models only.
final class SpendingGuardTests: XCTestCase {

    func testCommandCheckpointAsksThenDoubles() {
        let limit = SpendingGuard.defaultDailyLimitUSD
        XCTAssertEqual(SpendingGuard.evaluate(commandSpendUSD: 0.10, nextCheckpointUSD: 0.25, todaySpendUSD: 0.10, dailyLimitUSD: limit), .proceed)
        XCTAssertEqual(
            SpendingGuard.evaluate(commandSpendUSD: 0.27, nextCheckpointUSD: 0.25, todaySpendUSD: 0.40, dailyLimitUSD: limit),
            .askToContinue(spentUSD: 0.27)
        )
        // After "keep going", the next question comes when the cost has doubled.
        let next = SpendingGuard.nextCheckpoint(after: 0.25, spentUSD: 0.27)
        XCTAssertEqual(next, 0.54, accuracy: 0.0001)
        XCTAssertEqual(SpendingGuard.evaluate(commandSpendUSD: 0.40, nextCheckpointUSD: next, todaySpendUSD: 0.6, dailyLimitUSD: limit), .proceed)
        XCTAssertEqual(SpendingGuard.nextCheckpoint(after: 0.25, spentUSD: 0.10), 0.5, accuracy: 0.0001)
    }

    func testDailyLimitStopsBeforeTheNextModelCall() {
        XCTAssertEqual(
            SpendingGuard.evaluate(commandSpendUSD: 0, nextCheckpointUSD: 0.25, todaySpendUSD: 5.0, dailyLimitUSD: 5.0),
            .stopForDailyLimit(limitUSD: 5.0)
        )
        // The daily limit wins over the per-command question.
        XCTAssertEqual(
            SpendingGuard.evaluate(commandSpendUSD: 0.30, nextCheckpointUSD: 0.25, todaySpendUSD: 7.0, dailyLimitUSD: 5.0),
            .stopForDailyLimit(limitUSD: 5.0)
        )
        XCTAssertFalse(SpendingGuard.isOverDailyLimit(todaySpendUSD: 4.99, dailyLimitUSD: 5.0))
    }

    /// Normal use never meets the default: a month of everyday use costs well under a dollar.
    func testDefaultsSitFarAboveNormalUse() {
        let ownersBusiestPlausibleDay = 0.57
        XCTAssertGreaterThan(SpendingGuard.defaultDailyLimitUSD, ownersBusiestPlausibleDay * 5)
        XCTAssertTrue(SpendingGuard.dailyLimitChoicesUSD.contains(SpendingGuard.defaultDailyLimitUSD))
        XCTAssertEqual(SpendingGuard.sanitizedDailyLimit(nil), SpendingGuard.defaultDailyLimitUSD)
        XCTAssertEqual(SpendingGuard.sanitizedDailyLimit(-1), SpendingGuard.defaultDailyLimitUSD)
        XCTAssertEqual(SpendingGuard.sanitizedDailyLimit(.nan), SpendingGuard.defaultDailyLimitUSD)
        XCTAssertEqual(SpendingGuard.sanitizedDailyLimit(20), 20)
    }

    func testWordsAreShortAndSayHowToRaiseTheLimit() {
        XCTAssertEqual(SpendingGuard.checkpointQuestion(spentUSD: 0.25), "This has cost $0.25 so far. Keep going?")
        XCTAssertEqual(SpendingGuard.formatUSD(5), "$5.00")
        XCTAssertEqual(SpendingGuard.formatUSD(20), "$20")
        let reply = SpendingGuard.dailyLimitReply(limitUSD: 5)
        XCTAssertTrue(reply.contains("$5.00"))
        XCTAssertTrue(reply.contains("Daily spending limit in Settings"))
        for text in [reply, SpendingGuard.checkpointSpokenPrompt(spentUSD: 0.5), SpendingGuard.stoppedAtCheckpointReply(spentUSD: 0.5)] {
            XCTAssertFalse(text.contains("\u{2014}"), "no em dashes in UI text")
        }
    }

    /// Local models report $0, so they never move either limit.
    func testOnlyPaidUsageCounts() {
        XCTAssertEqual(JarvisPrompts.estimateCostUSD(modelID: "qwen3.5:9b", uncachedInput: 50_000, cachedRead: 0, output: 2_000, isLocalEndpoint: true), 0)
        XCTAssertGreaterThan(JarvisPrompts.estimateCostUSD(modelID: "claude-haiku-5-5", uncachedInput: 50_000, cachedRead: 0, output: 2_000), 0)
    }

    func testTodaysSpendComesFromTheDailyLedger() {
        let today = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today)!
        var buckets = RollingUsageLedger.record(into: [], inputTokens: 10, cachedReadTokens: 0, outputTokens: 1, estimatedUSD: 0.40, now: yesterday)
        buckets = RollingUsageLedger.record(into: buckets, inputTokens: 10, cachedReadTokens: 0, outputTokens: 1, estimatedUSD: 0.15, now: today)
        buckets = RollingUsageLedger.record(into: buckets, inputTokens: 10, cachedReadTokens: 0, outputTokens: 1, estimatedUSD: 0.05, now: today)
        XCTAssertEqual(RollingUsageLedger.spend(onDay: RollingUsageLedger.dayKey(for: today), in: buckets), 0.20, accuracy: 0.0001)
        XCTAssertEqual(RollingUsageLedger.spend(onDay: "1999-01-01", in: buckets), 0)
    }
}
