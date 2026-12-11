import Foundation

@main
struct UpdateGateTests {
    @MainActor static func main() {
        let gate = UpdateGate()
        var installs = 0
        assert(gate.postpone(busy: true) { installs += 1 })
        assert(gate.installationRequested)
        gate.resume(busy: true) // Recording, summarizing and exporting all stay busy.
        assert(installs == 0)
        gate.resume(busy: false)
        gate.resume(busy: false)
        assert(installs == 1) // A continuation is never invoked twice.
        assert(gate.installationRequested) // No new worker before replacement.
        gate.reset() // Cancellation/error lets the user record again.
        assert(!gate.installationRequested)
        assert(!gate.postpone(busy: false) { installs += 1 })
        gate.resume(busy: false)
        assert(installs == 1) // Sparkle itself continues when false is returned.
        gate.reset()
        _ = gate.postpone(busy: true) { installs += 1 }
        gate.reset()
        gate.resume(busy: false)
        assert(installs == 1)
        print("UpdateGate: 4 checks passed")
    }
}
