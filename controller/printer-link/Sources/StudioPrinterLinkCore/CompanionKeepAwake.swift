import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// The relay service's power assertion (§3.8). Polls every 60 s; holds
/// PreventUserIdleSystemSleep only on AC power and only while the user default
/// `KeepAwakeOnPower` is on (the default). The display may still sleep.
final class CompanionKeepAwake: @unchecked Sendable {
    struct System {
        var onACPower: () -> Bool
        var enabled: () -> Bool
        var create: () -> UInt32?
        var release: (UInt32) -> Void

        static let live = System(onACPower: {
            guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
            return (type as String) == kIOPMACPowerKey
        }, enabled: {
            CompanionPowerPolicy.enabled(stored: UserDefaults.standard.object(forKey: CompanionPowerPolicy.defaultsKey))
        }, create: {
            var id = IOPMAssertionID(0)
            let status = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn), CompanionPowerPolicy.reason as CFString, &id)
            return status == kIOReturnSuccess ? id : nil
        }, release: { _ = IOPMAssertionRelease($0) })
    }

    private let system: System
    private let queue = DispatchQueue(label: "org.polyform.Studio.companion-keep-awake")
    private var timer: DispatchSourceTimer?
    private(set) var assertion: UInt32?

    init(system: System = .live) { self.system = system }

    /// One decision: take or let go of the assertion. Exposed for tests.
    func evaluate() {
        let hold = CompanionPowerPolicy.shouldHold(onACPower: system.onACPower(), enabled: system.enabled())
        if hold, assertion == nil { assertion = system.create() }
        else if !hold, let id = assertion { system.release(id); assertion = nil }
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: CompanionPowerPolicy.pollSeconds)
        timer.setEventHandler { [weak self] in self?.evaluate() }
        self.timer = timer; timer.resume()
    }

    func stop() {
        queue.sync {
            timer?.cancel(); timer = nil
            if let id = assertion { system.release(id); assertion = nil }
        }
    }
}
