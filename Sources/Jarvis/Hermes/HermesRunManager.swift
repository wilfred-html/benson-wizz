import Foundation

/// Runs requests to Wiz (Hermes Agent on the user's server) in the background. Nothing here blocks or cancels
/// Benson's own work, and what Wiz answers is only ever shown and read aloud, never carried out as a command.
@MainActor
public final class HermesRunManager {
    public static let shared = HermesRunManager()

    private struct Run {
        let client: HermesClient
        var id: String?
        var step = "thinking"
        var stopRequested = false
        var approvalKey: String?
        var approvalTask: Task<Void, Never>?
    }

    /// Each followed run holds one connection, and the hardened session allows four per server.
    private static let maxRuns = 3
    /// Hermes keeps a finished run readable for a day.
    private static let giveUpAfter: TimeInterval = 24 * 60 * 60
    private static let spokenReplyLimit = 600

    private var runs: [UUID: Run] = [:]
    private var order: [UUID] = []
    /// The progress card as last shown. It is only updated in place while it is still the card on screen.
    private var progressCard: String?
    private var progressCardAt = Date.distantPast

    private init() {}

    // MARK: - Commands

    /// One line for the menu bar menu, or nil when Wiz has nothing to do for this Mac.
    public var summary: String? {
        guard let latest = order.last, let run = runs[latest] else { return nil }
        let others = order.count - 1
        return "Wiz is \(run.step)" + (others > 0 ? " (and \(others) more)" : "")
    }

    /// Returns at once. The work and its cards follow on their own.
    public func handle(_ command: HermesVoiceCommand) {
        Task { @MainActor in
            switch command {
            case .ask(let prompt): await ask(prompt)
            case .background(let prompt): await startBackgroundJob(prompt)
            case .status: showStatus()
            case .stop: stopAll()
            case .incomplete: AppState.shared.showReply("Say what Wiz should do in the same sentence.", autoHideAfter: 5)
            }
        }
    }

    public func stopAll() {
        guard !order.isEmpty else {
            AppState.shared.showReply("Wiz is not working on anything from this Mac.", autoHideAfter: 4)
            return
        }
        for key in order {
            runs[key]?.stopRequested = true
            runs[key]?.step = "stopping"
            clearApproval(key)
            // A run without an id yet is stopped as soon as the server names it.
            guard let run = runs[key], let id = run.id else { continue }
            Task { @MainActor in await self.stop(id, client: run.client) }
        }
        showProgress(force: true)
    }

    private func showStatus() {
        if order.isEmpty {
            AppState.shared.showReply("Wiz is not working on anything from this Mac.", autoHideAfter: 4)
        } else {
            showProgress(force: true)
        }
    }

    private func makeClient() throws -> HermesClient {
        try HermesClient(address: AppState.shared.hermesBaseURL, apiKey: KeychainStore.load(.hermes))
    }

    private func outgoing(_ prompt: String) -> String {
        AppState.shared.enablePrivacyShield ? PrivacyRedactor.redactText(prompt) : prompt
    }

    // MARK: - Background jobs

    private func startBackgroundJob(_ prompt: String) async {
        do {
            try await makeClient().startBackgroundJob(outgoing(prompt))
            AppState.shared.appendLog("Wiz: background job created")
            AppState.shared.showReply("Wiz has it. The answer will arrive in Telegram.", autoHideAfter: 6)
        } catch {
            showFailure(error)
        }
    }

    // MARK: - Runs

    private func ask(_ prompt: String) async {
        let client: HermesClient
        do { client = try makeClient() } catch { return showFailure(error) }
        guard order.count < Self.maxRuns else {
            AppState.shared.showReply("Wiz is already working on \(Self.maxRuns) things from this Mac. Wait for one, or say \"stop Wiz\".", autoHideAfter: 7)
            return
        }

        let key = UUID()
        runs[key] = Run(client: client)
        order.append(key)
        showProgress(force: true)
        defer {
            clearApproval(key)
            runs[key] = nil
            order.removeAll { $0 == key }
        }

        do {
            let id = try await start(outgoing(prompt), key: key, client: client)
            runs[key]?.id = id
            if runs[key]?.stopRequested == true { await stop(id, client: client) }
            await present(try await follow(id, key: key, client: client))
        } catch {
            await waitUntilQuiet(atMost: 60)
            showFailure(error)
        }
    }

    /// A lost reply is retried with the same idempotency key, so a request can never run twice.
    private func start(_ prompt: String, key: UUID, client: HermesClient) async throws -> String {
        for delay in [1.0, 3.0] {
            do {
                return try await client.startRun(prompt, idempotencyKey: key.uuidString)
            } catch HermesError.timedOut, HermesError.server(status: 503, message: _) {
                try await Task.sleep(for: .seconds(delay))
            }
        }
        return try await client.startRun(prompt, idempotencyKey: key.uuidString)
    }

    private func stop(_ id: String, client: HermesClient) async {
        do { try await client.stop(id) } catch { showFailure(error) }
    }

    /// Follows a run to its end through dropped connections and a sleeping Mac: live events while they flow,
    /// and the pollable status whenever they stop.
    private func follow(_ id: String, key: UUID, client: HermesClient) async throws -> HermesRunStatus {
        var sequence: Int?
        var hasEventStream = true
        var failures = 0
        var lastContact = Date()

        while true {
            if hasEventStream {
                do {
                    for try await event in client.events(of: id, after: sequence) {
                        sequence = event.sequence ?? sequence
                        if event.isTerminal { break }
                        await apply(event, id: id, key: key, client: client)
                    }
                } catch HermesError.runNotFound {
                    // The event buffer expires after five unread minutes. The status stays available.
                    hasEventStream = false
                } catch HermesError.unauthorized {
                    throw HermesError.unauthorized
                } catch {
                    // The status request below decides whether this was the stream or the whole connection.
                }
            }

            do {
                let status = try await client.status(of: id)
                failures = 0
                lastContact = Date()
                if status.isTerminal { return status }
                if status.state == .unknown {
                    try await client.acknowledgeLostRun(id, status: status)
                    throw HermesError.lostInRestart
                }
                if runs[key]?.step == "reconnecting" { setStep("working", key: key) }
                apply(status.approval, id: id, key: key, client: client)
            } catch let error as HermesError where error.isTransient {
                failures += 1
                if Date().timeIntervalSince(lastContact) > Self.giveUpAfter { throw error }
                setStep("reconnecting", key: key)
                if failures == 3 {
                    AppState.shared.showReply("Lost contact with Wiz. It keeps working on the server, and the answer will show here once the connection is back.", autoHideAfter: 8)
                }
            }
            let pause = failures > 0 ? min(Double(failures) * 3, 30) : (hasEventStream ? 1 : 3)
            try await Task.sleep(for: .seconds(pause))
        }
    }

    private func apply(_ event: HermesRunEvent, id: String, key: UUID, client: HermesClient) async {
        switch event.name {
        case "tool.started": setStep(Self.step(for: event), key: key)
        case "message.delta": setStep("writing the answer", key: key)
        default: break
        }
        // The status says whether a decision is still wanted: it may have been made on another device or timed out.
        guard event.name == "approval.request" || runs[key]?.approvalKey != nil else { return }
        if let status = try? await client.status(of: id) {
            apply(status.approval, id: id, key: key, client: client)
        }
    }

    nonisolated static func step(for event: HermesRunEvent) -> String {
        let tool = event.tool.replacingOccurrences(of: "_", with: " ")
        let detail = event.preview.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let shown = detail.count > 70 ? String(detail.prefix(70)) + "\u{2026}" : detail
        return "using \(tool.isEmpty ? "a tool" : tool)" + (shown.isEmpty ? "" : ": \(shown)")
    }

    private func setStep(_ step: String, key: UUID) {
        guard let run = runs[key], !run.stopRequested, run.step != step else { return }
        runs[key]?.step = step
        showProgress(force: false)
    }

    // MARK: - Approvals

    private func apply(_ approval: HermesApproval?, id: String, key: UUID, client: HermesClient) {
        guard let run = runs[key], !run.stopRequested else { return }
        guard let approval else { return clearApproval(key) }
        guard run.approvalKey != approval.key else { return }
        clearApproval(key)
        runs[key]?.approvalKey = approval.key
        runs[key]?.approvalTask = Task { @MainActor in
            await self.decide(approval, id: id, key: key, client: client)
        }
    }

    private func clearApproval(_ key: UUID) {
        runs[key]?.approvalTask?.cancel()
        runs[key]?.approvalTask = nil
        runs[key]?.approvalKey = nil
    }

    /// Asks with Benson's own confirmation card, once Benson is free. Always asks, even with confirmations
    /// switched off, and anything other than an explicit yes is a no.
    private func decide(_ approval: HermesApproval, id: String, key: UUID, client: HermesClient) async {
        await waitUntilQuiet(atMost: nil)
        guard !Task.isCancelled else { return }
        let approved = await SafetyGate.shared.requestVerbalConfirmation(for: SafetyRisk(
            reason: approval.detail.isEmpty ? "Hermes asked for approval" : approval.detail,
            summary: "Wiz wants to run a command on your server",
            preview: Self.approvalPreview(approval.command),
            allowSessionRemember: false,
            ignoresGlobalToggle: true
        ))
        let state = AppState.shared
        if state.phase == .confirming, state.pendingConfirmation == nil, !JarvisOrchestrator.shared.hasRunningTask {
            state.phase = .sleeping
            WakeAndSTTManager.shared.resetTranscriptBufferForIdle()
        }
        // Cancelled means the question was settled elsewhere, so there is nothing left to answer.
        guard !Task.isCancelled else { return }
        do {
            try await client.answer(approval, of: id, approved: approved)
            state.appendLog("Wiz: command \(approved ? "approved" : "denied")")
        } catch {
            // Forgetting the question lets the next status ask it again if it is still open.
            guard !Task.isCancelled else { return }
            runs[key]?.approvalKey = nil
            showFailure(error)
        }
    }

    /// The whole command when it fits on the confirmation card, otherwise its two ends and how much is missing.
    nonisolated static func approvalPreview(_ command: String) -> String {
        let line = command.replacingOccurrences(of: "\n", with: " \u{23CE} ")
        guard line.count > 340 else { return line }
        return "\(line.prefix(180)) [\(line.count - 280) characters not shown] \(line.suffix(100))"
    }

    // MARK: - Cards

    /// Waits while the user is speaking or deciding, or Benson is acting, so a card never talks over them.
    private func waitUntilQuiet(atMost limit: TimeInterval?) async {
        let start = Date()
        while !Task.isCancelled, limit.map({ Date().timeIntervalSince(start) < $0 }) ?? true {
            let state = AppState.shared
            let isBusy = JarvisOrchestrator.shared.hasRunningTask || state.pendingConfirmation != nil
                || !(state.phase == .sleeping || state.phase == .error)
            if !isBusy { return }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private func showProgress(force: Bool) {
        guard let summary else { return }
        let state = AppState.shared
        if !force {
            let isOnScreen = progressCard != nil && state.replyText == progressCard
            guard isOnScreen, Date().timeIntervalSince(progressCardAt) > 1.5 else { return }
        }
        state.showReply(summary, autoHideAfter: 20, speak: false, actionLabel: "Stop Wiz") {
            HermesRunManager.shared.stopAll()
        }
        progressCard = state.replyText
        progressCardAt = Date()
    }

    private func present(_ status: HermesRunStatus) async {
        await waitUntilQuiet(atMost: 60)
        let state = AppState.shared
        let output = status.output.trimmingCharacters(in: .whitespacesAndNewlines)
        switch status.state {
        case .cancelled, .interrupted:
            state.appendLog("Wiz: stopped")
            state.showReply("Wiz stopped before finishing.", autoHideAfter: 5)
        case .failed where output.isEmpty:
            showFailure(Self.failureText(status.error))
        default:
            let text = Self.answerText(output, stoppedShort: status.state == .failed)
            state.appendLog("Wiz: \(text)")
            SoundCuePlayer.shared.play(.done)
            state.showReply(
                text,
                autoHideAfter: min(60, max(12, Double(text.count) / 12)),
                speak: text.count <= Self.spokenReplyLimit
            )
            // A bare "yes" would go to Benson, which has not seen the question.
            ShortAnswerWindow.close()
        }
    }

    nonisolated static func answerText(_ output: String, stoppedShort: Bool) -> String {
        let answer = output.isEmpty ? "Wiz finished." : output
        return stoppedShort ? answer + "\n\nWiz stopped before finishing this." : answer
    }

    nonisolated static func failureText(_ error: String) -> String {
        error.isEmpty ? "Wiz could not finish this." : "Wiz could not finish this: \(error.prefix(240))"
    }

    private func showFailure(_ error: Error) {
        guard !(error is CancellationError) else { return }
        showFailure(error.localizedDescription, openSettings: (error as? HermesError)?.isSettingsProblem == true)
    }

    private func showFailure(_ text: String, openSettings: Bool = false) {
        var action: (@MainActor () -> Void)?
        if openSettings {
            action = { ErrorPresenter.perform(.openSettings) }
        }
        AppState.shared.appendLog("Wiz: \(text)")
        SoundCuePlayer.shared.play(.error)
        AppState.shared.showReply(
            text,
            autoHideAfter: 8,
            actionLabel: openSettings ? "Open Settings" : nil,
            isError: true,
            action: action
        )
    }
}
