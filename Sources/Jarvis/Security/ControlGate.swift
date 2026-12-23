import Foundation
import os

/// The one switch every click, key press, control press and screen capture passes through.
///
/// Stopping used to mean cancelling the task and trusting each step to notice. A step already handed to a
/// background queue did not, so it could still click after "Stopped". Now a stop or pause closes this gate first,
/// from whichever thread heard it, and input is refused at the point where it would reach macOS.
///
/// - A stop ends every action already under way, for good. New work opens the gate again.
/// - A pause refuses all input and all screen capture until it is lifted. An action that was under way when the pause
///   began does not carry on afterwards: the resumed task looks again and decides afresh.
public final class ControlGate: @unchecked Sendable {
    public static let shared = ControlGate()

    /// Who is holding Benson still. Each is lifted on its own, so resuming a task never ends a privacy pause.
    public enum Hold: Hashable, Sendable {
        case takeover
        case privacy
    }

    /// Permission for one action, good until the next stop or pause.
    public struct Ticket: Equatable, Sendable {
        fileprivate let generation: UInt64
    }

    /// After a stop, input stays refused this long unless new work begins. A step that was already queued arrives
    /// within milliseconds and finds the gate closed.
    public static let settleSeconds: TimeInterval = 1.0

    public static let refusal = "not executed: Benson was stopped or paused"

    private struct State {
        var generation: UInt64 = 0
        var closedUntil: TimeInterval = 0
        var holds: Set<Hold> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let now: @Sendable () -> TimeInterval

    public init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// Ends every action under way.
    public func stop() {
        let time = now()
        state.withLock {
            $0.generation &+= 1
            $0.closedUntil = time + Self.settleSeconds
        }
    }

    /// The user started something new. A pause stays in force.
    public func openForNewWork() {
        state.withLock { $0.closedUntil = 0 }
    }

    public func pause(_ hold: Hold) {
        state.withLock {
            $0.generation &+= 1
            $0.holds.insert(hold)
        }
    }

    public func resume(_ hold: Hold) {
        state.withLock { _ = $0.holds.remove(hold) }
    }

    /// Permission for an action that starts now, or nil while stopped or paused.
    public func begin() -> Ticket? {
        let time = now()
        return state.withLock { s in
            guard s.holds.isEmpty, time >= s.closedUntil else { return nil }
            return Ticket(generation: s.generation)
        }
    }

    public func isValid(_ ticket: Ticket) -> Bool {
        state.withLock { $0.generation == ticket.generation }
    }

    public var mayAct: Bool { begin() != nil }

    /// Screen capture stops for a pause, not for a stop.
    public var mayLook: Bool {
        state.withLock { $0.holds.isEmpty }
    }
}
