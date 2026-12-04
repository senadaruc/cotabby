import Foundation

/// How hard Cotabby's performance tuner may hold back, chosen in Settings → Performance.
///
/// Every mode works inside the user's own settings: tuning can shorten suggestions below the chosen
/// word range, slow the reaction to typing, or skip screen text, but it never lengthens anything
/// and never writes to the saved settings. Turning the mode to Off restores exactly what Settings say.
enum PerformanceTuningMode: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
    /// No tuning: every request uses the saved settings as they are.
    case off
    /// Fits suggestion length to each model's measured speed and to the lengths that get accepted,
    /// and pulls the battery levers when unplugged, in Low Power Mode, hot, or the GPU is contended.
    /// When the rest of the Mac is busy it holds back too; when memory is short it runs a smaller
    /// local model, and when memory is full Apple Intelligence (`SystemLoadFallbackPolicy`).
    case balanced
    /// The battery levers all the time, with a tighter latency target. Reacts to a loaded Mac the
    /// way Balanced does.
    case batterySaver
    /// Leaves length and model alone, and holds back only when the Mac is critically hot or its
    /// memory is full (then the local models are unloaded as in Balanced).
    case maxQuality

    static let `default`: PerformanceTuningMode = .balanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .balanced: return "Balanced"
        case .batterySaver: return "Battery Saver"
        case .maxQuality: return "Max Quality"
        }
    }

    var summary: String {
        switch self {
        case .off:
            return "Always use your settings exactly as they are."
        case .balanced:
            return "Fit length to each model's speed and what you accept; save energy on battery, when hot, or when the Mac is busy."
        case .batterySaver:
            return "Shorter suggestions, calmer typing reaction, and no screen text, all the time."
        case .maxQuality:
            return "Keep your length, context and model; hold back only when the Mac is critically hot or memory is full."
        }
    }
}
