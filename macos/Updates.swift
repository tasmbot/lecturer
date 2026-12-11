import AppKit
import SwiftUI
import Sparkle

@MainActor
final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate {
    let gate = UpdateGate()
    let isBusy: () -> Bool
    @Published var waiting = false
    @Published var enabled = false
    @Published var canCheck = false
    private var controller: SPUStandardUpdaterController?
    private var checkObservation: NSKeyValueObservation?

    init(isBusy: @escaping () -> Bool) { self.isBusy = isBusy; super.init() }

    func start(standalone: Bool) {
        // A checkout build must never be replaced by a distributed release.
        guard standalone else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        do {
            try controller.updater.start(); enabled = true
            checkObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
                let available = updater.canCheckForUpdates
                DispatchQueue.main.async { self?.canCheck = available }
            }
        }
        catch { NSLog("Lecturer updater: %@", error.localizedDescription) }
    }

    var automaticChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue; objectWillChange.send() }
    }

    func check() {
        guard canCheck else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        waiting = isBusy()
        return gate.postpone(busy: waiting, install: installHandler)
    }

    func resumeWhenIdle() { gate.resume(busy: isBusy()); if !isBusy() { waiting = false } }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        gate.reset(); waiting = false
        NSLog("Lecturer update ended: %@", error.localizedDescription)
    }
}

struct UpdateControls: View {
    @ObservedObject var updates: Updates
    var preferences = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if preferences {
                Text("Версия \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") · канал dev")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Автоматически проверять обновления", isOn: Binding(
                    get: { updates.automaticChecks }, set: { updates.automaticChecks = $0 }))
                    .disabled(!updates.enabled)
            }
            Button("Проверить обновления…") { updates.check() }.disabled(!updates.canCheck)
            if updates.waiting {
                Text("Обновление будет установлено после завершения записи и обработки конспекта.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
