import AppKit
import Foundation
import Security

/// Drives "Sign in with OpenRouter" for onboarding and Settings: opens the browser, waits for the approval, and
/// saves the new key to the Keychain exactly as a pasted OpenRouter key is saved.
@MainActor
final class OpenRouterSignInController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case waitingForBrowser
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    private var task: Task<Void, Never>?

    var isWaiting: Bool { phase == .waitingForBrowser }

    var failureMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    /// `onSaved` gets the saved key so the caller can check it the way it checks a pasted one.
    func start(onSaved: @escaping @MainActor (String) -> Void) {
        guard task == nil else { return }
        phase = .waitingForBrowser
        task = Task { [weak self] in
            let session = OpenRouterOAuth.makeExchangeSession()
            defer { session.finishTasksAndInvalidate() }
            let outcome: Result<String, Error>
            do {
                let key = try await OpenRouterOAuth.signIn(session: session) { url in
                    await MainActor.run { NSWorkspace.shared.open(url) }
                }
                outcome = .success(key)
            } catch {
                outcome = .failure(error)
            }
            self?.finish(outcome, onSaved: onSaved)
        }
    }

    func cancel() {
        task?.cancel()
    }

    private func finish(_ outcome: Result<String, Error>, onSaved: @MainActor (String) -> Void) {
        task = nil
        switch outcome {
        case .success(let key):
            let status = KeychainStore.saveWithStatus(key, for: .openRouter)
            guard status == errSecSuccess else {
                phase = .failed("Could not save key: \(KeychainStore.describeError(status))")
                return
            }
            AppState.shared.refreshKeychainStatus()
            phase = .idle
            NSApp.activate()
            onSaved(key)
        case .failure(let error):
            if (error as? OpenRouterOAuth.SignInError) == .cancelled || error is CancellationError {
                phase = .idle
            } else {
                phase = .failed((error as? LocalizedError)?.errorDescription ?? "Sign-in did not finish. Try again, or paste a key.")
            }
        }
    }
}
