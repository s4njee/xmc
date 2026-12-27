import Foundation
import IOKit.ps

/// When to prefer the low-power path over our own scaling.
enum EnergySaving: String, CaseIterable {
    case automatic, always, never

    /// Automatic saves on battery and in Low Power Mode, where it matters.
    var isWanted: Bool {
        switch self {
        case .always: true
        case .never: false
        case .automatic: ProcessInfo.processInfo.isLowPowerModeEnabled || Self.isOnBattery
        }
    }

    private static var isOnBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == kIOPSBatteryPowerValue
    }
}
