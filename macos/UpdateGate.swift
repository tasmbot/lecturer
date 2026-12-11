import Foundation

// Installation and starting a recording share the main actor. No worker may
// start after Sparkle has been allowed to replace the application bundle.
@MainActor
final class UpdateGate {
    private(set) var installationRequested = false
    private var pending: (() -> Void)?

    func postpone(busy: Bool, install: @escaping () -> Void) -> Bool {
        installationRequested = true
        if busy { pending = install }
        return busy
    }

    func resume(busy: Bool) {
        guard !busy, let install = pending else { return }
        pending = nil // Sparkle's continuation must be called exactly once.
        install()
    }

    func reset() { pending = nil; installationRequested = false }
}
