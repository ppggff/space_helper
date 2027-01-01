import Foundation
import IOKit.ps

/// Shared by all sessions. Reuse the existing maintenance tick rather than
/// polling IOKit from each sampler or every calibration segment.
@MainActor package enum MaintenancePower {
    package struct State: Equatable, Sendable {
        package let onBattery: Bool
        package let lowPower: Bool
        package let hot: Bool
        package var conserve: Bool { onBattery || lowPower || hot }
    }

    private static var sampledAt = -Double.infinity
    private static var cached = State(onBattery: false, lowPower: false, hot: false)
    package static var current: State {
        let info = ProcessInfo.processInfo
        let now = info.systemUptime
        if now - sampledAt >= 30 {
            let source = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
            let battery = source.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() as String? }
            cached = State(onBattery: battery == kIOPSBatteryPowerValue, lowPower: info.isLowPowerModeEnabled,
                           hot: info.thermalState == .serious || info.thermalState == .critical)
            sampledAt = now
        }
        return cached
    }
}
