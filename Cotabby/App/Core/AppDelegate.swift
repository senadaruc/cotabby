import AppKit
import Combine
import LaunchAtLogin
import Logging

/// File overview:
/// Starts the long-lived services that power permissions, focus tracking, suggestion generation,
/// overlay rendering, acceptance, and app updates. Dependency construction now lives in
/// `CotabbyAppEnvironment`, while `AppDelegate` focuses on lifecycle wiring and cross-subsystem
/// subscriptions.
///
/// In React terms, this is the top-level container that owns the long-lived stores/services.
/// SwiftUI renders views from these objects, but the view layer does not create or own them.
///
/// App lifecycle callbacks happen on the main thread; marking this type clarifies actor expectations.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let permissionManager: PermissionManager
    let runtimeModel: RuntimeBootstrapModel
    let modelDownloadManager: ModelDownloadManager
    let focusModel: FocusTrackingModel
    let inputMonitor: InputMonitor
    let appUpdateManager: AppUpdateManager
    let permissionGuidanceController: PermissionGuidanceController
    let suggestionSettings: SuggestionSettingsModel
    let foundationModelAvailabilityService: FoundationModelAvailabilityService
    let powerSourceMonitor: PowerSourceMonitor
    let mlxServerManager: MLXServerManager
    let menuResourceMonitor: MenuResourceMonitor
    let suggestionCoordinator: SuggestionCoordinator
    let inlineCommandCoordinator: InlineCommandCoordinator
    let welcomeCoordinator: WelcomeCoordinator
    let settingsCoordinator: SettingsCoordinator

    private let activationIndicatorController: ActivationIndicatorController
    private let fieldScopeMenuController: FieldScopeMenuController
    private let focusDebugOverlayController: FocusDebugOverlayController?
    /// Retained for the app's lifetime because the environment owns its own `cancellables` (the only
    /// subscriptions wiring the focus-poll-interval setting and the global-toggle hotkey rebind to the
    /// runtime). If the environment deallocated when `init` returned, those subscriptions would be
    /// cancelled and both settings would silently stop working until the next relaunch.
    private let environment: CotabbyAppEnvironment
    private var cancellables = Set<AnyCancellable>()
    private var didStartServices = false

    override init() {
        CotabbyLogger.bootstrap()

        // Build the dependency graph once up front so every scene/view observes the same
        // long-lived objects for the entire app session.
        let environment = CotabbyAppEnvironment()
        self.environment = environment
        permissionManager = environment.permissionManager
        runtimeModel = environment.runtimeModel
        modelDownloadManager = environment.modelDownloadManager
        focusModel = environment.focusModel
        inputMonitor = environment.inputMonitor
        appUpdateManager = environment.appUpdateManager
        permissionGuidanceController = environment.permissionGuidanceController
        suggestionSettings = environment.suggestionSettings
        foundationModelAvailabilityService = environment.foundationModelAvailabilityService
        powerSourceMonitor = environment.powerSourceMonitor
        mlxServerManager = environment.mlxServerManager
        menuResourceMonitor = environment.menuResourceMonitor
        suggestionCoordinator = environment.suggestionCoordinator
        inlineCommandCoordinator = environment.inlineCommandCoordinator
        welcomeCoordinator = environment.welcomeCoordinator
        settingsCoordinator = environment.settingsCoordinator
        activationIndicatorController = environment.activationIndicatorController
        fieldScopeMenuController = environment.fieldScopeMenuController
        focusDebugOverlayController = environment.focusDebugOverlayController
        super.init()

        // These closures bridge events across subsystems without forcing those subsystems
        // to know about each other directly.
        runtimeModel.onWillReloadModel = { [weak suggestionCoordinator] in
            suggestionCoordinator?.prepareForRuntimeModelSwitch()
        }

        modelDownloadManager.onModelDirectoryChanged = { [weak self] in
            self?.handleModelDirectoryChange()
        }

        // Combine subscriptions keep the app's long-lived services in sync as permission and
        // focus state changes over time.
        permissionManager.$inputMonitoringGranted
            .sink { [weak self] _ in
                self?.inputMonitor.refresh()
            }
            .store(in: &cancellables)

        // The fallback switches decide whether the local model stays loaded under Apple Intelligence,
        // so they re-evaluate the runtime just like an engine change does. The engine is the
        // effective one (the system-load fallback can hold it on Apple Intelligence while memory is
        // full), and lifting the fallback's load suspension is what starts the local model again.
        Publishers.CombineLatest4(
            suggestionSettings.effectiveEnginePublisher,
            suggestionSettings.$isAppleLanguageFallbackEnabled.removeDuplicates(),
            suggestionSettings.$keepsFallbackModelLoaded.removeDuplicates(),
            runtimeModel.$loadSuspensionReason.map { $0 != nil }.removeDuplicates()
        )
            .dropFirst()
            // `@Published` emits before the property changes, and the handler reads the live
            // properties (the engine, the suspension). Hopping to the next main-queue turn lets the
            // change land first; it also lets the system-load fallback finish applying a transition
            // (engine, memory, runtime, all in one turn) before the runtime is started or stopped.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.startRuntimeIfPreferredEngineRequiresIt()
            }
            .store(in: &cancellables)

        activationIndicatorController.onClick = { [weak self] iconFrame in
            self?.toggleFieldScopeMenu(anchorRect: iconFrame)
        }
        activationIndicatorController.onRewriteEnded = { [weak self] in
            guard let self else { return }
            self.updateActivationIndicator(for: self.focusModel.snapshot)
        }

        focusModel.$snapshot
            .sink { [weak self] snapshot in
                self?.dismissFieldScopeMenuIfFocusLeftTarget(snapshot)
                self?.updateActivationIndicator(for: snapshot)
                self?.focusDebugOverlayController?.update(for: snapshot)
            }
            .store(in: &cancellables)

        // Focus may stay on the same field while a menu action pauses or resumes Cotabby. React to
        // settings snapshots too so the field-edge indicator cannot remain visible during a pause.
        suggestionSettings.snapshotPublisher
            .dropFirst()
            .sink { [weak self] settings in
                guard let self else { return }
                self.updateActivationIndicator(for: self.focusModel.snapshot, settings: settings)
            }
            .store(in: &cancellables)

        if let focusDebugOverlayController {
            // @Published emits its new value before the property itself changes. Use `enabled`
            // directly so the panels respond immediately, including the initial stored value.
            suggestionSettings.$showDevelopmentDebugOverlays
                .removeDuplicates()
                .sink { [weak self, weak focusDebugOverlayController] enabled in
                    guard let self, let focusDebugOverlayController else { return }
                    focusDebugOverlayController.setEnabled(enabled)
                    self.focusModel.setPollingDiagnosticsEnabled(focusDebugOverlayController.isEnabled)
                    if focusDebugOverlayController.isEnabled {
                        focusDebugOverlayController.update(for: self.focusModel.snapshot)
                        focusDebugOverlayController.updateVisualContext(
                            status: self.suggestionCoordinator.visualContextStatus,
                            excerpt: self.suggestionCoordinator.latestVisualContextText
                        )
                    }
                }
                .store(in: &cancellables)

            focusModel.$latestPollEvent
                .compactMap { $0 }
                .sink { [weak focusDebugOverlayController] pollEvent in
                    focusDebugOverlayController?.updateFocusPolling(event: pollEvent)
                }
                .store(in: &cancellables)
        }

        suggestionCoordinator.$visualContextStatus
            .combineLatest(suggestionCoordinator.$latestVisualContextText)
            .sink { [weak self] status, excerpt in
                self?.focusDebugOverlayController?.updateVisualContext(
                    status: status,
                    excerpt: excerpt
                )
            }
            .store(in: &cancellables)

    }

    /// Starts runtime and polling services once AppKit reports that app launch finished.
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningUnderXCTest else {
            CotabbyLogger.app.info("Unit test host detected; skipping production service startup")
            return
        }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        CotabbyLogger.app.info(
            "Cotabby \(version) (build \(build)) launching on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        )
        applyLaunchAtLoginDefaultIfNeeded()
        // The local model (gigabytes) and memory's embedding model load only once the load monitor
        // has a first verdict, so a Mac that is already out of memory at login never maps a model
        // it would unload seconds later. A healthy Mac answers on the first reading; a tight one
        // within the few-second launch burst; with tuning off there is nothing to wait for.
        environment.startSystemLoadMonitoring()
        Task { [weak self] in
            await self?.environment.systemLoadMonitor.waitForLaunchVerdict()
            guard let self else { return }
            // The fallback decides one main-queue turn after its inputs change; apply the verdict's
            // decision now, so a full memory has already suspended loads before the start below.
            self.environment.systemLoadFallbackController.flushPendingInput()
            self.startRuntimeIfPreferredEngineRequiresIt()
            // Brings memory up only if the user switched Memory on; a no-op otherwise.
            self.environment.memoryController.startIfEnabled()
        }
        environment.startMLXEngine()
        focusModel.start()
        inputMonitor.start()
        appUpdateManager.start()
        suggestionCoordinator.start()
        inlineCommandCoordinator.start()
        environment.translationCoordinator.start()
        environment.answerCoordinator.start()
        environment.selectionRewriteCoordinator.start()
        environment.selectionTranslationCoordinator.start()
        welcomeCoordinator.presentIfNeeded()
        welcomeCoordinator.presentPermissionReminderIfNeeded()
        didStartServices = true
        CotabbyLogger.app.info("All services started")

        // A manual cold launch must remain recoverable after the user hides the only status item.
        // Login-item launches stay silent so hiding the icon does not make Settings appear after
        // every sign-in. The development argument deliberately overrides both policies.
        let wasSettingsExplicitlyRequested =
            ProcessInfo.processInfo.arguments.contains("-cotabby-open-settings")
        let shouldShowSettings = MenuBarRecoveryPolicy.shouldShowSettingsOnColdLaunch(
            isMenuBarIconVisible: suggestionSettings.isMenuBarIconVisible,
            wasLaunchedAtLogin: LaunchAtLogin.wasLaunchedAtLogin,
            wasSettingsExplicitlyRequested: wasSettingsExplicitlyRequested
        )
        if shouldShowSettings {
            if !suggestionSettings.isMenuBarIconVisible && !wasSettingsExplicitlyRequested {
                CotabbyLogger.app.info(
                    "Opening Settings because Cotabby launched with its menu bar icon hidden"
                )
            }
            settingsCoordinator.showSettings()
        }
    }

    /// Launch Services sends a reopen event when the user opens Cotabby while this accessory app is
    /// already running. When the status item is hidden, Settings is the app's only visible recovery
    /// surface, so reopening must reveal it instead of leaving the user with no apparent response.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if MenuBarRecoveryPolicy.shouldLetAppKitHandleReopen(
            isMenuBarIconVisible: suggestionSettings.isMenuBarIconVisible,
            hasVisibleWindows: flag,
            isSettingsWindowOpen: settingsCoordinator.isSettingsWindowOpen
        ) {
            // Let AppKit activate the app and bring the existing Settings window forward.
            return true
        }

        CotabbyLogger.app.info("Opening Settings because Cotabby was reopened with its menu bar icon hidden")
        settingsCoordinator.showSettings()
        return false
    }

    /// One-time default: enable Open at Login for every user (new and existing) the first time this
    /// build runs. The applied-flag persists the decision so any later opt-out the user makes is
    /// respected on subsequent launches and we only ever flip the toggle once per user.
    private func applyLaunchAtLoginDefaultIfNeeded() {
        let appliedKey = "cotabbyLaunchAtLoginDefaultApplied"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: appliedKey) else { return }
        LaunchAtLogin.isEnabled = true
        defaults.set(true, forKey: appliedKey)
        CotabbyLogger.app.info("Applied default Open at Login = true (one-time)")
    }

    /// Synchronously releases native runtime resources before AppKit calls `exit()`.
    ///
    /// `exit()` runs C++ static destructors that tear down the Metal device. If llama contexts
    /// are still live at that point, `ggml_metal_rsets_free` aborts. We MUST release them first
    /// — but we cannot use `.terminateLater` to do it: a deferred reply leaves the app alive
    /// long enough that macOS's "Quit & Reopen" TCC handshake (after a permission grant) does
    /// not propagate the new grant to the relaunched process, leaving users stuck on the
    /// permission reminder forever.
    ///
    /// The compromise: stop new work synchronously, then call `shutdownSync` which blocks up to
    /// ~1.5s for in-flight `generate()` calls to drain before forcing `engine.unloadModel()`.
    /// In the common case (no autocomplete mid-flight) this returns in milliseconds. If a
    /// generation is genuinely stuck, we accept the small risk of the original ggml crash over
    /// the larger UX bug of a broken permission flow.
    func applicationWillTerminate(_ notification: Notification) {
        guard didStartServices else {
            return
        }

        CotabbyLogger.app.info("Cotabby terminating, releasing services")
        // Asks memory to stop indexing and refuse further writes; exiting frees the model anyway.
        environment.memoryController.stop()
        activationIndicatorController.hide(reason: "Activation indicator hidden because Cotabby is terminating.")
        focusDebugOverlayController?.hide()
        suggestionCoordinator.stop()
        // Write the field being typed in now; the debounced background save may not have run yet.
        environment.typingHistoryStore.flush()
        inlineCommandCoordinator.stop()
        environment.translationCoordinator.stop()
        environment.answerCoordinator.stop()
        environment.selectionRewriteCoordinator.stop()
        environment.selectionTranslationCoordinator.stop()
        inputMonitor.stop()
        focusModel.stop()

        // Waits at most 3 s for mlx_lm.server to exit (SIGKILL after that), so quitting Cotabby
        // never leaves a Python process holding the model's memory.
        // Both servers (autocomplete's and the rewrite one) get SIGTERM first, then share the wait.
        environment.mlxRewriteServer.prepareForShutdown()
        MLXServerManager.shutdownSync(
            [environment.mlxServerManager, environment.mlxRewriteServer.manager], timeoutSeconds: 3)
        runtimeModel.shutdownSync(timeoutSeconds: 1.5)
    }

    /// Shows or hides the field-edge Cotabby icon based on focus state, global enable, and the
    /// user's indicator toggle. Where autocomplete is off for the app or window the icon stays,
    /// dimmed, because clicking it is how the user turns autocomplete back on there.
    private func updateActivationIndicator(
        for snapshot: FocusSnapshot,
        settings: SuggestionSettingsSnapshot? = nil
    ) {
        let settings = settings ?? suggestionSettings.snapshot
        guard settings.isGloballyEnabled,
              !settings.isTemporarilyPaused,
              case .supported = snapshot.capability,
              let context = snapshot.context
        else {
            activationIndicatorController.hide(reason: "Activation indicator hidden.")
            return
        }

        let windowKey = WindowFeatureScope.windowKey(
            bundleIdentifier: snapshot.bundleIdentifier, windowTitle: context.featureScopeWindowTitle
        )
        let disabledApps = WindowFeatureScope.effectiveDisabledApps(
            settings.disabledAppBundleIdentifiers,
            bundleIdentifier: snapshot.bundleIdentifier,
            windowOverride: environment.windowFeatureOverrides.override(for: .autocomplete, windowKey: windowKey)
        )
        // The field's own frame, not `inputFrameRect`: that one is widened to the parent container
        // (and a 500pt minimum) for card placement, which in WhatsApp is the whole chat bar, so the
        // icon landed left of the attachment button instead of beside the message field.
        activationIndicatorController.show(
            enabled: suggestionSettings.showIndicator,
            caretRect: context.caretRect,
            inputFrameRect: context.elementFrameRect ?? context.inputFrameRect,
            dimmed: disabledApps.contains(snapshot.bundleIdentifier ?? "")
        )
    }

    // MARK: - Field icon popup

    /// Opens (or, on a second click, closes) the Autocomplete/Translate popup for the focused
    /// app and window. The target is captured now so the popup keeps editing this window.
    private func toggleFieldScopeMenu(anchorRect: CGRect) {
        if fieldScopeMenuController.isShown {
            fieldScopeMenuController.dismiss()
            return
        }
        let snapshot = focusModel.snapshot
        guard let bundleIdentifier = snapshot.bundleIdentifier else { return }
        // Presence and length only: titles name chats and documents, so the text is not logged.
        CotabbyLogger.focus.info(
            "Field scope popup opened",
            metadata: [
                "stage": .string("field-scope-menu"),
                "field_window_title_length": .stringConvertible(snapshot.context?.windowTitle?.count ?? -1),
                "app_window_title_length": .stringConvertible(snapshot.context?.appFocusedWindowTitle?.count ?? -1),
                "has_context": .string(snapshot.context == nil ? "no" : "yes")
            ]
        )
        let target = FieldScopeTarget(
            bundleIdentifier: bundleIdentifier,
            applicationName: snapshot.applicationName,
            windowTitle: snapshot.context?.featureScopeWindowTitle
        )
        // The Memory row needs the current source list; load it while the popup opens.
        Task { await environment.memoryControl.refresh() }
        let menu = FieldScopeMenuView(
            target: target,
            suggestionSettings: suggestionSettings,
            translationPreferences: environment.translationPreferences,
            windowOverrides: environment.windowFeatureOverrides,
            memoryControl: environment.memoryControl,
            onChange: { [weak self] feature in self?.handleFieldScopeChange(feature) },
            onOpenSettings: { [weak self] in
                self?.fieldScopeMenuController.dismiss()
                self?.settingsCoordinator.showSettings()
            }
        )
        fieldScopeMenuController.show(menu, for: target, anchorRect: anchorRect)
    }

    /// Applies a popup change right away instead of waiting for the next keystroke or tick.
    private func handleFieldScopeChange(_ feature: ScopedFeature) {
        switch feature {
        case .autocomplete:
            suggestionCoordinator.handleWindowFeatureOverrideChange()
            updateActivationIndicator(for: focusModel.snapshot)
        case .translation:
            environment.translationCoordinator.handleScopeChange()
            environment.selectionTranslationCoordinator.handleScopeChange()
        case .answers:
            environment.answerCoordinator.handleScopeChange()
        case .multiLine, .memory:
            // Generation inputs, not gates: the next request resolves the new choice, and the
            // suggestion already on screen stays until typing replaces it.
            break
        }
    }

    /// Closes the popup once the user is typing in a different app or window, so it never edits a
    /// window other than the one it names. A missing bundle or title is AX flicker, not a move.
    private func dismissFieldScopeMenuIfFocusLeftTarget(_ snapshot: FocusSnapshot) {
        guard let target = fieldScopeMenuController.target,
              let bundleIdentifier = snapshot.bundleIdentifier
        else { return }
        let windowKey = WindowFeatureScope.windowKey(
            bundleIdentifier: bundleIdentifier, windowTitle: snapshot.context?.featureScopeWindowTitle
        )
        if bundleIdentifier != target.bundleIdentifier
            || (windowKey != nil && target.windowKey != nil && windowKey != target.windowKey) {
            fieldScopeMenuController.dismiss()
        }
    }

    /// Warm the local runtime only when the user is actually on a local engine path.
    /// This avoids noisy startup failures and wasted work for Apple Intelligence users.
    private func startRuntimeIfPreferredEngineRequiresIt() {
        // While memory is full the system-load fallback has already unloaded the runtime and
        // refuses loads; neither starting nor stopping it again here would change anything.
        guard runtimeModel.loadSuspensionReason == nil else { return }
        switch suggestionSettings.effectiveEngine {
        case .llamaOpenSource:
            runtimeModel.startIfNeeded()
        case .appleIntelligence
            where suggestionSettings.isAppleLanguageFallbackEnabled && suggestionSettings.keepsFallbackModelLoaded:
            // The user chose to keep the fallback model ready, so an unsupported language gets a
            // suggestion without first waiting several seconds for the model to load.
            runtimeModel.startIfNeeded()
        case .appleIntelligence, .openAICompatible, .mlx:
            // Switching away must release Metal buffers and the mapped GGUF. Otherwise an Ollama
            // user still pays the duplicate memory cost the external endpoint is meant to avoid.
            // MLX loads its own copy of the weights in mlx_lm.server, so the llama model must not
            // stay resident beside it.
            runtimeModel.stop()
        }
    }

    /// Model availability can change after downloads or manual file drops. Re-scan first, then
    /// warm the runtime only if the current engine choice needs it.
    private func handleModelDirectoryChange() {
        runtimeModel.refreshAvailableModels()
        startRuntimeIfPreferredEngineRequiresIt()
    }

    /// Xcode's app-hosted unit tests launch the real menu-bar app binary before loading the test
    /// bundle. Those tests instantiate focused services directly, so starting global taps, focus
    /// polling, update checks, and the llama runtime in the host process only adds side effects and can
    /// crash before a test assertion runs. The environment variable is supplied by XCTest only.
    private static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}
