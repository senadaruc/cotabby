import Foundation

/// File overview:
/// Holds every model load at launch until the system-load monitor's first verdict, then applies
/// the fallback's decision and starts the models.
///
/// Why its own type: launch starts the suggestion pipeline at once, so a keystroke or a prewarm
/// can ask for the local model long before the verdict. Without a hold that request maps the
/// user's full model (gigabytes, and a load that cannot be interrupted) into a Mac the verdict is
/// about to call out of memory. The ordering is the whole point and is easy to get wrong in
/// `AppDelegate`'s launch code, so it lives here with tests of its own.
///
/// Owned by `AppDelegate` for the launch only; its collaborators are passed as closures (the
/// monitor's verdict, the fallback controller's flush, the runtime's and memory's holds, and the
/// app's normal model start), so this type depends on none of them.
@MainActor
struct LaunchModelLoadHold {
    /// Returns once the load monitor has its launch verdict (at once while tuning is off).
    var waitForVerdict: @MainActor () async -> Void
    /// Applies the fallback's decision for that verdict, so a full memory has suspended loads
    /// before the hold is lifted.
    var applyFallbackDecision: @MainActor () -> Void
    /// Holds (true) or allows (false) the local model's and the embedding model's loads.
    var setLoadsHeld: @MainActor (Bool) -> Void
    /// The app's normal start of the models the current settings need.
    var startModels: @MainActor () -> Void

    /// Puts the hold in place now, synchronously, so nothing started after this call can load a
    /// model, and returns the task that lifts it after the verdict.
    @discardableResult
    func begin() -> Task<Void, Never> {
        setLoadsHeld(true)
        return Task { @MainActor in
            await waitForVerdict()
            applyFallbackDecision()
            setLoadsHeld(false)
            startModels()
        }
    }
}
