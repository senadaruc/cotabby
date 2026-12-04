import Foundation

/// File overview:
/// The machine conditions the performance tuner reacts to, as one plain value.
///
/// Why its own type: the signals come from five different places (the power source, Low Power
/// Mode, the thermal state, the GPU's own statistics, and the whole Mac's memory and CPU load from
/// `SystemLoadMonitor`), each with its own notification shape.
/// `PerformanceConditionsMonitor` gathers them; everything downstream, the tuning policy, the logs
/// and the Performance pane, reads this one value, so they can never disagree about why Cotabby is
/// holding back.

/// The Mac's thermal state in Cotabby's own terms, so stored and logged values do not depend on
/// `ProcessInfo.ThermalState`'s raw integers.
enum ThermalLevel: String, Codable, Equatable, Sendable, CaseIterable {
    case nominal
    case fair
    case serious
    case critical

    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }
}

struct PerformanceConditions: Equatable, Sendable {
    /// One reason the Mac is under pressure. Several can hold at once; `pressures` lists them in
    /// the order the UI names them.
    enum Pressure: String, Equatable, Sendable {
        case battery
        case lowPowerMode
        case hot
        case gpuContended
        /// The rest of the Mac saturates the CPU or is tightening memory (`SystemLoadLevel.busy`).
        case systemBusy
        /// Memory is short enough that a smaller local model runs (`SystemLoadLevel.memoryShort`).
        case memoryShort
        /// Memory is full: local models are unloaded (`SystemLoadLevel.memorySevere`).
        case memoryFull
    }

    var isOnBattery: Bool
    var isLowPowerMode: Bool
    var thermal: ThermalLevel
    /// The whole GPU's busy share across every app (0-100), or nil when it was not read.
    var deviceGPUBusyPercent: Double?
    /// How hard the rest of the Mac pushes on memory and CPU, from `SystemLoadMonitor` (normal
    /// while tuning is off, because nothing is sampled then). One level, not one pressure per
    /// signal: the steps are cumulative, and the pane names the heaviest.
    var systemLoad: SystemLoadLevel = .normal

    /// Plugged in, cool, and an idle GPU: nothing to react to.
    static let unconstrained = PerformanceConditions(
        isOnBattery: false, isLowPowerMode: false, thermal: .nominal, deviceGPUBusyPercent: nil
    )

    /// Above this whole-GPU share another app (a game, a video export, a second model) is using the
    /// GPU hard, and a suggestion decode would compete with it for the same cores.
    static let gpuContentionPercent: Double = 85

    var pressures: [Pressure] {
        var result: [Pressure] = []
        // The system load comes first: when memory is full it is why the engine changed, the
        // most consequential thing the pane has to explain.
        switch systemLoad {
        case .normal: break
        case .busy: result.append(.systemBusy)
        case .memoryShort: result.append(.memoryShort)
        case .memorySevere: result.append(.memoryFull)
        }
        if isOnBattery { result.append(.battery) }
        if isLowPowerMode { result.append(.lowPowerMode) }
        if thermal == .serious || thermal == .critical { result.append(.hot) }
        if let busy = deviceGPUBusyPercent, busy >= Self.gpuContentionPercent { result.append(.gpuContended) }
        return result
    }
}
