import Foundation

/// Spending limits for paid cloud models. Local models report $0 and never count.
///
/// - Per command, automatic and with no setting: once a single command has cost
///   `firstCommandCheckpointUSD`, Benson pauses and asks whether to keep going (the normal
///   confirmation card and voice), and asks again each time that command's cost doubles.
/// - Daily: one setting, the daily limit. Its default is far above normal use (well under a
///   dollar a month) but stops a runaway loop the same day. When today's spend reaches it, Benson
///   stops before the next model call and says how to raise it.
public enum SpendingGuard {
    public static let firstCommandCheckpointUSD = 0.25
    public static let defaultDailyLimitUSD = 5.0
    /// The choices offered for the daily limit.
    public static let dailyLimitChoicesUSD: [Double] = [1, 2, 5, 10, 20, 50, 100]

    public enum Decision: Equatable, Sendable {
        case proceed
        /// The command has cost `spentUSD` so far: ask before the next model call.
        case askToContinue(spentUSD: Double)
        /// Today's spend has reached the daily limit: stop before the next model call.
        case stopForDailyLimit(limitUSD: Double)
    }

    /// Checked before each model call of a command.
    public static func evaluate(
        commandSpendUSD: Double,
        nextCheckpointUSD: Double,
        todaySpendUSD: Double,
        dailyLimitUSD: Double
    ) -> Decision {
        if isOverDailyLimit(todaySpendUSD: todaySpendUSD, dailyLimitUSD: dailyLimitUSD) {
            return .stopForDailyLimit(limitUSD: dailyLimitUSD)
        }
        if commandSpendUSD >= nextCheckpointUSD {
            return .askToContinue(spentUSD: commandSpendUSD)
        }
        return .proceed
    }

    public static func isOverDailyLimit(todaySpendUSD: Double, dailyLimitUSD: Double) -> Bool {
        dailyLimitUSD > 0 && todaySpendUSD >= dailyLimitUSD
    }

    /// After "keep going", the next question comes when the command's cost has doubled.
    public static func nextCheckpoint(after checkpointUSD: Double, spentUSD: Double) -> Double {
        max(checkpointUSD, spentUSD, firstCommandCheckpointUSD) * 2
    }

    /// A saved limit, or the default when none was saved or the value is not usable.
    public static func sanitizedDailyLimit(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw > 0 else { return defaultDailyLimitUSD }
        return min(raw, 10_000)
    }

    public static func formatUSD(_ usd: Double) -> String {
        let value = max(0, usd)
        if value >= 10, value.rounded() == value { return String(format: "$%.0f", value) }
        return String(format: "$%.2f", value)
    }

    public static func checkpointQuestion(spentUSD: Double) -> String {
        "This has cost \(formatUSD(spentUSD)) so far. Keep going?"
    }

    public static func checkpointSpokenPrompt(spentUSD: Double) -> String {
        "\(checkpointQuestion(spentUSD: spentUSD)) Say allow or deny."
    }

    public static func stoppedAtCheckpointReply(spentUSD: Double) -> String {
        "Stopped. This command cost \(formatUSD(spentUSD))."
    }

    public static func dailyLimitReply(limitUSD: Double) -> String {
        "Benson stopped: today's spending limit of \(formatUSD(limitUSD)) is reached. To raise it, change Daily spending limit in Settings, under Activity."
    }
}
