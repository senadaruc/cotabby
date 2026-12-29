import AppKit
import Combine
import Foundation
import Logging

/// File overview:
/// Builds Cotabby's long-lived dependency graph in one place. This is the app's composition model:
/// services are constructed once here, then handed to `AppDelegate` and the UI as shared owners.
///
/// In frontend terms, this plays the role of a top-level dependency container or provider tree.
/// The important architectural idea is that creation happens in one place, while usage happens
/// elsewhere. That keeps lifecycle ownership easy to follow.
@MainActor
final class CotabbyAppEnvironment {
    let permissionManager: PermissionManager
    let runtimeModel: RuntimeBootstrapModel
    let modelDownloadManager: ModelDownloadManager
    let focusModel: FocusTrackingModel
    let inputMonitor: InputMonitor
    /// Temporarily pauses Calendar AX traversal only while its date/time editor is active.
    let calendarAccessibilityCaptureGuard: CalendarAccessibilityCaptureGuard
    let appUpdateManager: AppUpdateManager
    let permissionGuidanceController: PermissionGuidanceController
    let suggestionSettings: SuggestionSettingsModel
    let openAICompatibleConnectionModel: OpenAICompatibleConnectionModel
    /// MLX engine services, created once and kept for the app's lifetime. Settings observes them;
    /// `startMLXEngine()` (called by AppDelegate outside the test host) starts their work.
    let mlxToolchainProvisioner: MLXToolchainProvisioner
    let mlxServerManager: MLXServerManager
    /// The second, on-demand MLX server that Rewrite with MLX uses (on autocomplete's MLX model).
    let mlxRewriteServer: MLXRewriteServerController
    let menuResourceMonitor: MenuResourceMonitor
    let mlxModelDownloader: MLXModelDownloader
    let foundationModelAvailabilityService: FoundationModelAvailabilityService
    let powerSourceMonitor: PowerSourceMonitor
    /// Process-lifetime Low Power Mode observer shared with suggestion orchestration.
    let lowPowerModeMonitor: LowPowerModeMonitor
    /// Detects when a composing input method (Japanese kana, Chinese pinyin, Korean hangul, ...) is
    /// active so `SuggestionInserter` commits accepted text through an IME-safe path instead of a
    /// synthetic keystroke the input method would swallow. See `KeyboardInputSourceMonitor`.
    let keyboardInputSourceMonitor: KeyboardInputSourceMonitor
    let clipboardContextProvider: ClipboardContextProvider
    let suggestionCoordinator: SuggestionCoordinator
    let emojiPickerController: EmojiPickerController
    let macroController: MacroController
    let inlineCommandCoordinator: InlineCommandCoordinator
    let emojiUsageStore: EmojiUsageStore
    let welcomeCoordinator: WelcomeCoordinator
    let huggingFaceSearchService: HuggingFaceSearchService
    let performanceMetricsStore: PerformanceMetricsStore
    /// Performance tuning: learned per-model profiles, machine conditions, and the tuner that turns
    /// them into per-request decisions. Held here so they live as long as the app.
    let modelProfileStore: ModelPerformanceProfileStore
    let performanceConditionsMonitor: PerformanceConditionsMonitor
    let performanceTuner: PerformanceTuner
    /// The whole Mac's memory and CPU load (sampled only while tuning is on), and the fallback that
    /// runs a smaller model or Apple Intelligence while memory is short or full.
    let systemLoadMonitor: SystemLoadMonitor
    let systemLoadFallbackController: SystemLoadFallbackController
    let qualityMetricsStore: SuggestionQualityMetricsStore
    let typingHistoryStore: TypingHistoryStore
    /// Conversation memory: the controller owns the engine's lifecycle (on/off, its embedding
    /// model, the encryption key); the control model is what the Memory pane reads and acts through.
    let memoryController: MemoryEngineController
    let memoryControl: MemoryControlModel
    /// Answers the suggestion pipeline's memory lookups (`SuggestionMemoryProviding`).
    let memoryRetriever: MemoryRetriever
    let translationPreferences: TranslationPreferencesStore
    let translationCoordinator: TranslationCoordinator
    /// Drafts answers to questions from memory and offers them on a card in empty replies.
    let answerCoordinator: AnswerCoordinator
    /// Selection rewrite: the popup flow plus the preferences and Keychain credential the Settings
    /// pane edits. The same instances are shared with the engine, so a saved change applies at once.
    let rewritePreferences: RewritePreferencesStore
    let rewriteCredentials: RewriteCredentialVault
    let selectionRewriteCoordinator: SelectionRewriteCoordinator
    let selectionTranslationCoordinator: SelectionTranslationCoordinator
    let settingsCoordinator: SettingsCoordinator
    let activationIndicatorController: ActivationIndicatorController
    /// Per-window Autocomplete/Translate choices made from the field icon.
    let windowFeatureOverrides: WindowFeatureOverrideStore
    /// The popup the field icon opens.
    let fieldScopeMenuController: FieldScopeMenuController
    let focusDebugOverlayController: FocusDebugOverlayController?

    private var cancellables = Set<AnyCancellable>()
    /// Serializes `apply(_:)` calls to the MLX server manager: each new task awaits the previous
    /// one, so a quick engine switch and switch-back reach the manager in order.
    private var mlxApplyChain: Task<Void, Never>?

    init() {
        CotabbyLogger.app.info("Building dependency graph")
        let configuration = SuggestionConfiguration.standard
        let permissionManager = PermissionManager()
        let permissionGuidanceController = PermissionGuidanceController(
            permissionManager: permissionManager
        )
        let runtimeManager = LlamaRuntimeManager()
        let runtimeModel = RuntimeBootstrapModel(runtimeManager: runtimeManager)
        let modelDownloadManager = ModelDownloadManager()
        let endpointCredentialStore = KeychainOpenAICompatibleCredentialStore()
        let suggestionSettings = SuggestionSettingsModel(
            configuration: configuration,
            endpointCredentialStore: endpointCredentialStore
        )
        let openAICompatibleClient = OpenAICompatibleAPIClient()
        let openAICompatibleConnectionModel = OpenAICompatibleConnectionModel(
            client: openAICompatibleClient
        )
        let mlxPaths = MLXPaths.standard()
        let mlxToolchainProvisioner = MLXToolchainProvisioner.live(paths: mlxPaths)
        let mlxServerManager = MLXServerManager.live(paths: mlxPaths)
        let mlxModelDownloader = MLXModelDownloader.live()
        // The rewrite server is a second manager with its own pid file, so the launch-time orphan
        // sweep and the two stop paths can tell the two processes apart.
        let mlxRewriteServer = MLXRewriteServerController(
            manager: MLXServerManager.live(paths: mlxPaths, pidFileURL: mlxPaths.rewriteServerPIDFile, label: "rewrite"),
            toolchain: { [weak mlxToolchainProvisioner] in mlxToolchainProvisioner?.state ?? .checking },
            cachedModels: { [weak mlxModelDownloader] in mlxModelDownloader?.cachedModels },
            rejectedModels: { [weak mlxModelDownloader] in mlxModelDownloader?.rejectedModels ?? [:] }
        )
        let foundationModelAvailabilityService = FoundationModelAvailabilityService()
        let powerSourceMonitor = PowerSourceMonitor()
        let lowPowerModeMonitor = LowPowerModeMonitor()
        let keyboardInputSourceMonitor = KeyboardInputSourceMonitor()
        let suppressionController = InputSuppressionController()
        let inputMonitor = InputMonitor(
            permissionProvider: { permissionManager.inputMonitoringGranted },
            suppressionController: suppressionController
        )
        let calendarAccessibilityCaptureGuard = CalendarAccessibilityCaptureGuard()
        inputMonitor.globalToggleKeyCodeProvider = { suggestionSettings.globalToggleKeyCode }
        inputMonitor.globalToggleKeyModifiersProvider = { suggestionSettings.globalToggleKeyModifiers }
        inputMonitor.onGlobalToggleHotkey = { [weak suggestionSettings] in
            suggestionSettings?.toggleGloballyEnabled()
        }
        // Stop the deep AX walk when Cotabby is disabled for the focused app or while Calendar's
        // fragile date/time editor is active. The latter is interaction-scoped: Calendar text fields
        // still resolve normally, unlike the old app-wide suppression workaround for #544.
        // Measures the cursor of terminals that report none (Ghostty) from their pixels; lives as long
        // as focus tracking, which it asks to resolve again whenever it has a new measurement.
        let terminalCursorTracker = TerminalCursorTracker()
        let focusModel = FocusTrackingModel(
            permissionProvider: { permissionManager.accessibilityGranted },
            ignoredBundleIdentifier: Bundle.main.bundleIdentifier,
            // The Context pane's live-preview field is the single sanctioned spot where Cotabby may
            // complete inside its own UI; the focus tracker recognises it by this AX identifier.
            selfCaptureAllowedElementIdentifier: ContextLivePreview.accessibilityIdentifier,
            isCaptureSuppressedForBundle: { bundleIdentifier in
                guard suggestionSettings.isGloballyEnabled,
                      !suggestionSettings.isTemporarilyPaused
                else { return true }
                if let bundleIdentifier,
                   suggestionSettings.isApplicationDisabled(bundleIdentifier: bundleIdentifier) {
                    return true
                }
                return calendarAccessibilityCaptureGuard.shouldSuppressCapture(
                    for: bundleIdentifier
                )
            },
            terminalCursorProvider: terminalCursorTracker,
            // No mail app's recipient fields are read yet, so a mail being written gets no memory.
            composeRecipientReader: NoComposeRecipientReader()
        )
        // A click is how a user leaves a composer inside the same app, so the focus tracker hears
        // about it too: a field that vanishes right after a click is published at once rather than
        // held as a host redraw. Set here, once both receivers exist.
        inputMonitor.onPointerDown = { [weak calendarAccessibilityCaptureGuard, weak focusModel] point in
            calendarAccessibilityCaptureGuard?.handlePointerDown(atAccessibilityPoint: point)
            focusModel?.notePointerDown()
        }
        terminalCursorTracker.onFixUpdated = { [weak focusModel] in
            focusModel?.refreshNow()
        }
        // The snapshot is poll-based, so after a fast app switch the closure may briefly
        // evaluate against the previous app's identity until the next AX poll fires. This
        // is the same race the downstream evaluator already has — not a new regression.
        inputMonitor.shouldProcessEventsProvider = { [weak focusModel] in
            guard suggestionSettings.isGloballyEnabled,
                  !suggestionSettings.isTemporarilyPaused
            else { return false }
            guard let snapshot = focusModel?.snapshot else { return true }
            if calendarAccessibilityCaptureGuard.shouldSuppressCapture(
                for: snapshot.bundleIdentifier
            ) {
                return false
            }
            if TerminalAppDetector.isTerminal(bundleIdentifier: snapshot.bundleIdentifier) { return false }
            if let bundleID = snapshot.bundleIdentifier,
               suggestionSettings.isApplicationDisabled(bundleIdentifier: bundleID) {
                return false
            }
            return true
        }
        // Resolve against the latest focus snapshot so each keystroke uses that app's binding.
        // The snapshot can briefly lag a fast switch, matching the evaluator race above.
        inputMonitor.acceptanceBindingProvider = { [weak focusModel] in
            let binding = suggestionSettings.resolvedAcceptBinding(
                forBundleIdentifier: focusModel?.snapshot.bundleIdentifier
            )
            return (binding.keyCode, binding.modifiers)
        }
        inputMonitor.fullAcceptanceBindingProvider = { [weak focusModel] in
            let binding = suggestionSettings.resolvedFullAcceptBinding(
                forBundleIdentifier: focusModel?.snapshot.bundleIdentifier
            )
            return (binding.keyCode, binding.modifiers)
        }
        let appUpdateManager = AppUpdateManager()
        let welcomeCoordinator = WelcomeCoordinator(
            permissionManager: permissionManager,
            permissionGuidanceController: permissionGuidanceController,
            runtimeModel: runtimeModel,
            modelDownloadManager: modelDownloadManager,
            suggestionSettings: suggestionSettings,
            foundationModelAvailabilityService: foundationModelAvailabilityService
        )
        let huggingFaceSearchService = HuggingFaceSearchService()
        let performanceMetricsStore = PerformanceMetricsStore()
        // Always-on quality counters (generated / shown / suppressed-by-reason / accepted).
        // Counters only, no content, so unlike latency tracking there is no opt-in gate.
        let qualityMetricsStore = SuggestionQualityMetricsStore()
        // Live CPU/RAM graph backing for the Performance pane. Holds no state until the pane asks it
        // to start sampling, so constructing it eagerly here costs nothing.
        // With MLX the model runs in a separate server process, so the sampler adds that process's
        // CPU and memory while one is running; otherwise the graph would read near zero.
        let systemMetricsStore = SystemMetricsStore(sampler: { [weak mlxServerManager, weak mlxRewriteServer] in
            // Autocomplete's server and the rewrite server (when it is up) both count.
            let pids = MainActor.assumeIsolated {
                [mlxServerManager?.runningProcessIdentifier, mlxRewriteServer?.manager.runningProcessIdentifier].compactMap { $0 }
            }
            var sample = SystemResourceSampler.sample(extraProcessIDs: pids)
            sample.includesMLXServer = !pids.isEmpty
            return sample
        })
        // Compact CPU/RAM/GPU line in the menu bar popover. It samples with its own baselines
        // (`MenuResourceSampler`) so it cannot disturb the Performance pane's CPU deltas.
        let menuResourceSampler = MenuResourceSampler()
        let menuResourceMonitor = MenuResourceMonitor(
            sample: { [weak mlxServerManager, weak mlxRewriteServer] in
                let pids = MainActor.assumeIsolated {
                    [mlxServerManager?.runningProcessIdentifier, mlxRewriteServer?.manager.runningProcessIdentifier].compactMap { $0 }
                }
                return menuResourceSampler.sample(extraProcessIDs: pids)
            },
            onStop: { menuResourceSampler.reset() }
        )
        // What the performance tuner has learned per model (speed, accepted lengths), and the
        // machine conditions it reacts to. Both are cheap until a request asks: the GPU is read at
        // most every few seconds, and only while tuning is on.
        let modelProfileStore = ModelPerformanceProfileStore()
        // Samples nothing until `startSystemLoadMonitoring` turns it on with the tuning mode.
        let systemLoadMonitor = SystemLoadMonitor()
        let performanceConditionsMonitor = PerformanceConditionsMonitor(
            powerSourceMonitor: powerSourceMonitor,
            lowPowerModeMonitor: lowPowerModeMonitor,
            systemLoad: systemLoadMonitor.$level.eraseToAnyPublisher()
        )
        let suggestionInserter = SuggestionInserter(suppressionController: suppressionController)

        // Augmented translation: Apple Translation first, the selected Open Source model for pairs
        // Apple does not cover. Off until the user turns it on in Settings → Translation.
        let translationPreferences = TranslationPreferencesStore()
        let translationService = TranslationService(
            apple: AppleTranslationEngine(),
            local: LocalModelTranslationEngine(
                runtimeManager: runtimeManager,
                hasModel: { [weak runtimeModel] in runtimeModel?.selectedModelFilename != nil }
            )
        )
        let translationCoordinator = TranslationCoordinator(
            preferences: translationPreferences,
            service: translationService,
            capture: WindowScreenshotService(),
            overlay: TranslationOverlayController(),
            focusModel: focusModel,
            inserter: suggestionInserter,
            hotkey: TranslationHotkeyTap(suppressionController: suppressionController),
            isAllowed: { [weak suggestionSettings, weak lowPowerModeMonitor] bundleIdentifier in
                guard let suggestionSettings else { return false }
                let settings = suggestionSettings.snapshot
                let lowPower = (lowPowerModeMonitor?.isLowPowerModeEnabled ?? false)
                    && settings.isLowPowerModeAutoDisableEnabled
                return settings.isGloballyEnabled && !settings.isTemporarilyPaused && !lowPower
                    && !settings.disabledAppBundleIdentifiers.contains(bundleIdentifier)
            }
        )
        // Commit accepted text through an IME-safe path (Accessibility / paste) while a composing IME
        // is active; a synthetic keystroke would be re-absorbed into composition and the accept would
        // silently fail.
        suggestionInserter.isComposingIMEActiveProvider = { [weak keyboardInputSourceMonitor] in
            keyboardInputSourceMonitor?.isComposingIMEActive ?? false
        }
        let overlayController = OverlayController(
            suggestionSettings: suggestionSettings,
            baselineCalibrator: HostBaselineCalibrator(),
            faceMemoryDefaults: .standard
        )
        let activationIndicatorController = ActivationIndicatorController()
        let windowFeatureOverrides = WindowFeatureOverrideStore()
        translationCoordinator.windowOverrides = windowFeatureOverrides
        let clipboardContextProvider = ClipboardContextProvider()
        let clipboardRelevanceFilter = ClipboardRelevanceFilter()
        let screenshotContextGenerator = ScreenshotContextGenerator()
        let visualContextCoordinator = VisualContextCoordinator(
            screenshotContextGenerator: screenshotContextGenerator,
            screenRecordingPermissionProvider: { permissionManager.screenRecordingGranted }
        )
        let foundationModelEngine: any SuggestionGenerating
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            foundationModelEngine = FoundationModelSuggestionEngine(
                availabilityService: foundationModelAvailabilityService
            )
            CotabbyLogger.app.info("Foundation model engine available")
        } else {
            foundationModelEngine = UnavailableSuggestionEngine(
                message: foundationModelAvailabilityService.userVisibleMessage
            )
            CotabbyLogger.app.info("Foundation model engine unavailable (macOS version)")
        }
        #else
        foundationModelEngine = UnavailableSuggestionEngine(
            message: foundationModelAvailabilityService.userVisibleMessage
        )
        CotabbyLogger.app.info("Foundation model engine unavailable (SDK)")
        #endif

        let router = SuggestionEngineRouter(
            suggestionSettings: suggestionSettings,
            foundationModelEngine: foundationModelEngine,
            llamaEngine: LlamaSuggestionEngine(runtimeManager: runtimeManager),
            performanceMetricsStore: performanceMetricsStore,
            qualityMetricsStore: qualityMetricsStore,
            llamaModelNameProvider: { [weak runtimeManager] in
                runtimeManager?.currentModelFilename
            },
            openAICompatibleEngine: OpenAICompatibleSuggestionEngine(
                client: openAICompatibleClient,
                configurationProvider: { [weak suggestionSettings] in
                    guard let suggestionSettings else {
                        throw OpenAICompatibleClientError.invalidResponse
                    }
                    return try suggestionSettings.openAICompatibleConfiguration
                },
                apiKeyProvider: { [weak suggestionSettings] in
                    try suggestionSettings?.openAICompatibleAPIKey()
                }
            ),
            endpointModelNameProvider: { [weak suggestionSettings] in
                suggestionSettings?.openAICompatibleModelName.nonEmpty
            },
            profileStore: modelProfileStore,
            mlxEngine: OpenAICompatibleSuggestionEngine.mlx(
                client: openAICompatibleClient,
                serverManager: mlxServerManager
            ),
            mlxModelNameProvider: { [weak suggestionSettings] in
                suggestionSettings?.mlxModelID.nonEmpty
            }
        )
        router.conditionsProvider = { [weak performanceConditionsMonitor] in
            performanceConditionsMonitor?.conditions
        }
        let routedEngine: any SuggestionGenerating = router
        // The tuner keys its learning the way the router records it, so the model a request is
        // tuned for is the model whose finished generations taught it.
        let performanceTuner = PerformanceTuner(
            suggestionSettings: suggestionSettings,
            conditionsMonitor: performanceConditionsMonitor,
            profileStore: modelProfileStore,
            modelKeyProvider: { [weak runtimeManager, weak suggestionSettings] engine in
                let modelName: String?
                switch engine {
                case .appleIntelligence: modelName = "Apple Intelligence"
                case .llamaOpenSource: modelName = runtimeManager?.currentModelFilename ?? "Llama"
                case .openAICompatible: modelName = suggestionSettings?.openAICompatibleModelName.nonEmpty ?? "Local Endpoint"
                case .mlx: modelName = suggestionSettings?.mlxModelID.nonEmpty ?? "MLX"
                }
                return modelName.map { GenerationStats.modelKey(engine: engine, modelName: $0) }
            }
        )
        // Under `-cotabby-debug` with `cotabbyDebugForcedSuggestion` set, every request answers with
        // that fixed text so ghost placement can be measured deterministically without a model.
        // Typing history owns its own encrypted archive. Inside the XCTest host it starts empty and
        // never opens the real archive or Keychain item, so tests cannot read or overwrite it.
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let typingHistoryStore = TypingHistoryStore(loadsArchive: !isTestHost)
        // Phrase shortcuts answer from history before the router runs. The live engine kind is
        // read per request so a power-source switch to the endpoint stops shortcuts immediately.
        let historyAwareEngine = TypingHistoryPhraseEngine(
            wrapping: routedEngine,
            history: typingHistoryStore,
            engineKind: { [weak suggestionSettings] in suggestionSettings?.selectedEngine ?? .openAICompatible }
        )
        let suggestionEngine: any SuggestionGenerating = DebugForcedSuggestionEngine.isConfigured()
            ? DebugForcedSuggestionEngine(wrapping: historyAwareEngine)
            : historyAwareEngine

        // Per-user emoji recents/frequency. Built before the settings coordinator so the
        // "Clear History" control can reach it, and before the picker which reads and writes it.
        let emojiUsageStore = EmojiUsageStore()

        // Conversation memory. Constructing the controller loads nothing: it reads paths and the
        // enabled flag. `AppDelegate` starts it after launch.
        // Indexing waits while a suggestion is generating: both use the GPU, and the suggestion
        // is what the user is waiting for.
        let memoryController = MemoryEngineController(
            isOnACPower: { [weak powerSourceMonitor] in powerSourceMonitor?.isPluggedIn ?? false },
            isGenerating: { [weak router] in (router?.generationsInFlight ?? 0) > 0 }
        )
        let memoryHistorySync = MemoryHistorySync(
            engine: { [weak memoryController] in memoryController?.engine },
            isOnACPower: { [weak powerSourceMonitor] in powerSourceMonitor?.isPluggedIn ?? false }
        )
        let memoryControl = MemoryControlModel(controller: memoryController, historySync: memoryHistorySync)
        let memoryRetriever = MemoryRetriever(engine: { [weak memoryController] in memoryController?.engine })
        // Answers: drafted on this Mac (Apple Intelligence or the local model, never the endpoint)
        // from memory, offered on a card at the caret. The shared inserter pastes an accepted draft.
        let answerCoordinator = AnswerCoordinator(
            focusModel: focusModel,
            memory: memoryController,
            resolver: IncomingMessageResolver(
                engine: { [weak memoryController] in memoryController?.engine },
                historySync: memoryHistorySync,
                sourcesByBundle: { [weak memoryRetriever] in memoryRetriever?.sourcesByBundle ?? [:] }
            ),
            draftEngine: AnswerDraftEngine(
                runtimeManager: runtimeManager,
                // The local model drafts only when it is the engine the user chose, so answers never
                // load a model behind an Apple Intelligence, MLX or endpoint user's back.
                // The effective engine: while memory is full the local model is unloaded and
                // answers are drafted by Apple Intelligence like suggestions are.
                hasLocalModel: { [weak runtimeModel, weak suggestionSettings] in
                    suggestionSettings?.effectiveEngine == .llamaOpenSource && runtimeModel?.selectedModelFilename != nil
                },
                availability: foundationModelAvailabilityService
            ),
            card: AnswerCardController(),
            keyTap: TemporaryKeyTap(suppressionController: suppressionController),
            inserter: suggestionInserter,
            isAllowed: { [weak suggestionSettings, weak lowPowerModeMonitor, weak permissionManager] snapshot in
                Self.isCotabbyOn(at: snapshot, settings: suggestionSettings, lowPowerModeMonitor: lowPowerModeMonitor,
                                 permissionManager: permissionManager)
            },
            windowOverrides: windowFeatureOverrides
        )


        // Selection rewrite: its own preferences and Keychain item, a local and an API provider, and
        // memory gathered from the conversation in focus. Shares the inserter and llama runtime.
        // Built once here: the same store and credential instances feed the Settings pane and the engine.
        let rewritePreferences = RewritePreferencesStore(
            appleIntelligence: foundationModelAvailabilityService.state
        )
        // One Keychain item per cloud service, so switching services keeps every key.
        let rewriteCredentials = RewriteCredentialVault()
        let anthropicClient = AnthropicMessagesClient()
        let rewriteModelList = RewriteModelListService(client: openAICompatibleClient, anthropic: anthropicClient)
        // No rewrite-only models: every local provider reuses what autocomplete is set up with.
        let rewriteEngine = RewriteEngine(
            appleIntelligence: AppleIntelligenceRewriteProvider(availability: foundationModelAvailabilityService),
            openSource: OpenSourceRewriteProvider(
                runtimeManager: runtimeManager,
                hasLocalModel: { [weak runtimeModel] in runtimeModel?.selectedModelFilename != nil }
            ),
            localEndpoint: LocalEndpointRewriteProvider(
                client: openAICompatibleClient,
                configuration: { [weak suggestionSettings] in try Self.endpointConfiguration(of: suggestionSettings) },
                apiKey: { [weak suggestionSettings] in try suggestionSettings?.openAICompatibleAPIKey() }
            ),
            mlx: MLXRewriteProvider(
                controller: mlxRewriteServer,
                autocompleteServer: mlxServerManager,
                autocompleteEngine: { [weak suggestionSettings] in suggestionSettings?.selectedEngine ?? .llamaOpenSource },
                modelID: { [weak suggestionSettings] in suggestionSettings?.mlxModelID ?? "" },
                client: openAICompatibleClient
            ),
            api: APIRewriteProvider(
                client: openAICompatibleClient,
                anthropic: anthropicClient,
                preferences: { [weak rewritePreferences] in rewritePreferences?.preferences ?? .defaults },
                credentials: { [weak rewriteCredentials] service in
                    rewriteCredentials?.store(for: service) ?? InMemoryOpenAICompatibleCredentialStore()
                }
            ),
            // "Same as autocomplete" follows the engine that answers now, so a full memory moves
            // rewrites to Apple Intelligence with suggestions instead of reloading the local model.
            autocompleteEngine: { [weak suggestionSettings] in suggestionSettings?.effectiveEngine ?? .llamaOpenSource },
            // "Same as autocomplete" stays on this Mac when autocomplete's endpoint is on another host.
            endpointHostScope: { [weak suggestionSettings] in try? Self.endpointConfiguration(of: suggestionSettings).hostScope },
            preferences: { [weak rewritePreferences] in rewritePreferences?.preferences ?? .defaults }
        )
        // The app gate for Translate on Select, which has no focused input to judge (a read-only
        // selection): the same global, pause, Low Power Mode and disabled-app checks that
        // `SelectionRewriteEligibility.isAppAllowed` makes for Rewrite, minus the per-domain rule.
        let isAppAllowed: @MainActor (String) -> Bool = { [weak suggestionSettings, weak lowPowerModeMonitor] bundleIdentifier in
            guard let suggestionSettings else { return false }
            let settings = suggestionSettings.snapshot
            let lowPower = (lowPowerModeMonitor?.isLowPowerModeEnabled ?? false) && settings.isLowPowerModeAutoDisableEnabled
            return settings.isGloballyEnabled && !settings.isTemporarilyPaused && !lowPower
                && !settings.disabledAppBundleIdentifiers.contains(bundleIdentifier)
        }
        let selectionRewriteCoordinator = SelectionRewriteCoordinator(
            snapshots: focusModel.$snapshot.eraseToAnyPublisher(),
            // `@Published` emits the new value before the store's property changes, so the coordinator
            // acts on the emitted value; `dropFirst` skips the replayed current one.
            enabledChanges: rewritePreferences.$preferences.map(\.isEnabled).removeDuplicates().dropFirst().eraseToAnyPublisher(),
            currentSnapshot: { [weak focusModel] in focusModel?.snapshot ?? .inactive },
            refreshFocus: { [weak focusModel] in focusModel?.refreshNow() },
            presenter: SelectionRewritePanelController(indicator: activationIndicatorController),
            output: LiveSelectionRewriteTextOutput(inserter: suggestionInserter),
            engine: rewriteEngine,
            memory: RewriteMemoryGatherer(
                search: MemoryEngineRewriteSearch(engine: { [weak memoryController] in memoryController?.engine }),
                sourcesByBundle: { [weak memoryRetriever] in memoryRetriever?.sourcesByBundle ?? [:] },
                // The field icon's per-window memory switch; off means no memory for this rewrite.
                isAllowed: { [weak memoryRetriever] input in
                    let key = WindowFeatureScope.windowKey(
                        bundleIdentifier: input.bundleIdentifier, windowTitle: input.featureScopeWindowTitle
                    )
                    return memoryRetriever?.windowMemoryOverride(key) != false
                }
            ),
            preferences: { [weak rewritePreferences] in rewritePreferences?.preferences ?? .defaults },
            isAppAllowed: { [weak suggestionSettings, weak lowPowerModeMonitor] input in
                SelectionRewriteEligibility.isAppAllowed(
                    for: input,
                    settings: suggestionSettings?.snapshot,
                    isLowPowerModeEnabled: lowPowerModeMonitor?.isLowPowerModeEnabled ?? false,
                    disabledDomains: PerDomainDisableSettings.disabledDomains()
                )
            },
            hotkey: TranslationHotkeyTap(suppressionController: suppressionController),
            keyTap: TemporaryKeyTap(suppressionController: suppressionController),
            writingLanguages: { [weak suggestionSettings] in suggestionSettings?.responseLanguages ?? [] },
            setFixesMistakes: { [weak rewritePreferences] in rewritePreferences?.setFixesMistakes($0) }
        )
        // Translate on Select: a selection anywhere (editable or not), read once after the gesture ends,
        // translated by the Rewrite provider, shown in a strip that never takes the keyboard.
        let selectionTranslationCoordinator = SelectionTranslationCoordinator(
            preferences: translationPreferences,
            currentSnapshot: { [weak focusModel] in focusModel?.snapshot ?? .inactive },
            frontmostApplication: {
                guard let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier else { return nil }
                return (app.processIdentifier, bundle)
            },
            pointerLocation: { NSEvent.mouseLocation },
            isAppAllowed: isAppAllowed,
            windowOverride: { [weak windowFeatureOverrides] bundle, title in
                windowFeatureOverrides?.override(
                    for: .translation,
                    windowKey: WindowFeatureScope.windowKey(bundleIdentifier: bundle, windowTitle: title)
                )
            },
            wandFrame: { [weak activationIndicatorController] in activationIndicatorController?.rewriteIconFrame },
            presenter: SelectionTranslationPanelController(),
            reader: ReadOnlySelectionReader(),
            events: SelectionEventMonitor(),
            engine: rewriteEngine,
            output: LiveSelectionRewriteTextOutput(inserter: suggestionInserter),
            hotkey: CarbonHotKey()
        )
        // The Rewrite popup and the translation strip must not stack on the same selection.
        selectionRewriteCoordinator.onPopupOpened = { [weak selectionTranslationCoordinator] in
            selectionTranslationCoordinator?.hide()
        }
        let settingsCoordinator = SettingsCoordinator(
            appUpdateManager: appUpdateManager,
            permissionManager: permissionManager,
            permissionGuidanceController: permissionGuidanceController,
            suggestionSettings: suggestionSettings,
            openAICompatibleConnectionModel: openAICompatibleConnectionModel,
            mlxToolchainProvisioner: mlxToolchainProvisioner,
            mlxServerManager: mlxServerManager,
            mlxModelDownloader: mlxModelDownloader,
            foundationModelAvailabilityService: foundationModelAvailabilityService,
            runtimeModel: runtimeModel,
            modelDownloadManager: modelDownloadManager,
            huggingFaceSearchService: huggingFaceSearchService,
            performanceMetricsStore: performanceMetricsStore,
            qualityMetricsStore: qualityMetricsStore,
            systemMetricsStore: systemMetricsStore,
            performanceTuner: performanceTuner,
            modelProfileStore: modelProfileStore,
            onShowWelcome: { [weak welcomeCoordinator] in
                welcomeCoordinator?.showWelcome()
            },
            clearEmojiHistory: { emojiUsageStore.clear() },
            typingHistoryStore: typingHistoryStore,
            memoryController: memoryController,
            memoryControl: memoryControl,
            translationPreferences: translationPreferences,
            translationService: translationService,
            rewritePreferences: rewritePreferences,
            rewriteCredentials: rewriteCredentials,
            rewriteModelList: rewriteModelList,
            rewriteEngine: rewriteEngine
        )

        let interactionState = SuggestionInteractionState()
        let workController = SuggestionWorkController()
        // Constructed once at app scope so the underlying `NSSpellChecker` document tag survives
        // across coordinator state transitions instead of churning per keystroke.
        // Words the user kept after undoing an automatic fix persist in the app's preferences.
        let spellChecker = CurrentWordSpellChecker(keptWordsDefaults: .standard)
        // No launch-time preload: a fully built index costs tens of MB resident for a feature that
        // is only consulted once the typo gate actually finds a misspelling, and the first
        // consultation triggers the same background build (`cachedIndexOrRequestLoad`) with the
        // designed NSSpellChecker fallback ranking corrections until it lands. The only cost of
        // staying cold is that the first correction or two after launch rank via the system
        // checker instead of corpus frequency.
        let symSpellCorrector = SymSpellCorrector(
            preloadLanguage: nil
        )
        let suggestionCoordinator = SuggestionCoordinator(
            permissionManager: permissionManager,
            lowPowerModeProvider: lowPowerModeMonitor,
            focusModel: focusModel,
            inputMonitor: inputMonitor,
            overlayController: overlayController,
            suggestionInserter: suggestionInserter,
            suggestionEngine: suggestionEngine,
            suggestionSettings: suggestionSettings,
            clipboardContextProvider: clipboardContextProvider,
            clipboardRelevanceFilter: clipboardRelevanceFilter,
            visualContextCoordinator: visualContextCoordinator,
            interactionState: interactionState,
            workController: workController,
            configuration: configuration,
            spellChecker: spellChecker,
            symSpellCorrector: symSpellCorrector,
            spellingLanguageResolver: SpellingLanguageResolver(),
            qualityMetricsStore: qualityMetricsStore,
            historyProvider: typingHistoryStore
        )

        // The emoji picker is a sibling to the suggestion coordinator. It reuses the input monitor,
        // focus model, and inserter, but owns its own trigger state machine and floating panel.
        let emojiPickerController = EmojiPickerController(
            // Deferred: decoding and indexing the bundled emoji catalog costs a few MB of resident
            // strings that most sessions never use; the picker builds it on first `:` capture.
            matcherProvider: { EmojiMatcher(catalog: EmojiCatalog.bundled()) },
            panel: EmojiPickerPanelController(),
            focusModel: focusModel,
            inputMonitor: inputMonitor,
            inserter: suggestionInserter,
            isEnabled: { suggestionSettings.isEmojiPickerEnabled },
            emojiPreferences: { suggestionSettings.emojiVariantPreferences },
            emojiUsage: { emojiUsageStore.snapshot() },
            recordEmojiUsage: { emojiUsageStore.record(alias: $0) }
        )
        // The macro preview is a second inline-command provider, on the `/` sigil. It reuses the same
        // input monitor, focus model, and inserter as the emoji picker, and renders a single-row
        // preview near the caret.
        let macroController = MacroController(
            engine: MacroEngine.standard(),
            panel: InlinePreviewPanelController(),
            focusModel: focusModel,
            inserter: suggestionInserter,
            isEnabled: { suggestionSettings.isMacroExpansionEnabled },
            acceptKeyLabel: {
                suggestionSettings.emojiPickerAcceptKeyLabel(
                    forBundleIdentifier: focusModel.snapshot.bundleIdentifier
                )
            },
            isWordAcceptKey: { inputMonitor.isWordAcceptKey($0) }
        )
        // One coordinator fans every keystroke out to both inline-command controllers and owns the
        // input monitor's single capture decider and interception flag, which the `:` and `/` features
        // share. It is given first look at every keystroke the suggestion coordinator receives.
        let inlineCommandCoordinator = InlineCommandCoordinator(
            emoji: emojiPickerController,
            macro: macroController,
            inputMonitor: inputMonitor
        )
        // The coordinator asks for the focused window's own choice through a closure, so it does not
        // depend on the concrete store (and its tests need no UserDefaults).
        suggestionCoordinator.windowAutocompleteOverride = { [weak windowFeatureOverrides] snapshot in
            windowFeatureOverrides?.override(
                for: .autocomplete,
                windowKey: WindowFeatureScope.windowKey(
                    bundleIdentifier: snapshot.bundleIdentifier, windowTitle: snapshot.context?.featureScopeWindowTitle
                )
            )
        }
        suggestionCoordinator.windowMultiLineOverride = { [weak windowFeatureOverrides] windowKey in
            windowFeatureOverrides?.override(for: .multiLine, windowKey: windowKey)
        }
        suggestionCoordinator.performanceTuning = { [weak performanceTuner] settings in
            performanceTuner?.tuning(for: settings) ?? .unchanged
        }
        suggestionCoordinator.recordShownForTuning = { [weak modelProfileStore] modelKey, words in
            modelProfileStore?.recordShown(modelKey: modelKey, words: words)
        }
        suggestionCoordinator.recordAcceptedForTuning = { [weak modelProfileStore] modelKey, shownWords in
            modelProfileStore?.recordAccepted(modelKey: modelKey, shownWords: shownWords)
        }
        memoryRetriever.windowMemoryOverride = { [weak windowFeatureOverrides] windowKey in
            windowFeatureOverrides?.override(for: .memory, windowKey: windowKey)
        }
        memoryRetriever.isAllowedByTuning = { [weak performanceTuner, weak suggestionSettings] in
            guard let performanceTuner, let suggestionSettings else { return true }
            return performanceTuner.tuning(for: suggestionSettings.snapshot).allowsMemoryRetrieval
        }
        // Whether Cotabby is on at all is `isAllowed`'s rule; this is only the tuner's say.
        answerCoordinator.isAllowedByTuning = { [weak performanceTuner, weak suggestionSettings] in
            guard let performanceTuner, let suggestionSettings else { return true }
            return performanceTuner.tuning(for: suggestionSettings.snapshot).allowsMemoryRetrieval
        }
        answerCoordinator.isEnabledForApplication = { [weak memoryController] bundleIdentifier in
            !(memoryController?.engine?.configuration.answers.disabledApps.contains(bundleIdentifier) ?? true)
        }
        suggestionCoordinator.memoryProvider = memoryRetriever
        suggestionCoordinator.emojiInputObserver = { [weak inlineCommandCoordinator] event in
            inlineCommandCoordinator?.observe(event) ?? false
        }

        self.permissionManager = permissionManager
        self.runtimeModel = runtimeModel
        self.modelDownloadManager = modelDownloadManager
        self.focusModel = focusModel
        self.inputMonitor = inputMonitor
        self.calendarAccessibilityCaptureGuard = calendarAccessibilityCaptureGuard
        self.appUpdateManager = appUpdateManager
        self.permissionGuidanceController = permissionGuidanceController
        self.suggestionSettings = suggestionSettings
        self.openAICompatibleConnectionModel = openAICompatibleConnectionModel
        self.mlxToolchainProvisioner = mlxToolchainProvisioner
        self.mlxServerManager = mlxServerManager
        self.mlxRewriteServer = mlxRewriteServer
        self.menuResourceMonitor = menuResourceMonitor
        self.mlxModelDownloader = mlxModelDownloader
        self.foundationModelAvailabilityService = foundationModelAvailabilityService
        self.powerSourceMonitor = powerSourceMonitor
        self.lowPowerModeMonitor = lowPowerModeMonitor
        self.keyboardInputSourceMonitor = keyboardInputSourceMonitor
        self.clipboardContextProvider = clipboardContextProvider
        self.suggestionCoordinator = suggestionCoordinator
        self.emojiPickerController = emojiPickerController
        self.macroController = macroController
        self.inlineCommandCoordinator = inlineCommandCoordinator
        self.emojiUsageStore = emojiUsageStore
        self.welcomeCoordinator = welcomeCoordinator
        self.huggingFaceSearchService = huggingFaceSearchService
        self.performanceMetricsStore = performanceMetricsStore
        self.qualityMetricsStore = qualityMetricsStore
        self.typingHistoryStore = typingHistoryStore
        self.memoryController = memoryController
        self.memoryControl = memoryControl
        self.memoryRetriever = memoryRetriever
        self.modelProfileStore = modelProfileStore
        self.performanceConditionsMonitor = performanceConditionsMonitor
        self.performanceTuner = performanceTuner
        self.systemLoadMonitor = systemLoadMonitor
        let systemLoadFallbackController = SystemLoadFallbackController(
            inputs: SystemLoadFallbackController.inputs(
                level: systemLoadMonitor.$level.eraseToAnyPublisher(),
                mode: suggestionSettings.$performanceTuningMode.eraseToAnyPublisher(),
                selectedEngine: suggestionSettings.$selectedEngine.eraseToAnyPublisher(),
                selectedModel: runtimeModel.$selectedModelFilename.eraseToAnyPublisher(),
                availableModels: runtimeModel.$availableModels.eraseToAnyPublisher(),
                appleIntelligenceAvailable: foundationModelAvailabilityService.$state.map(\.isAvailable).eraseToAnyPublisher()
            ),
            targets: Self.systemLoadFallbackTargets(
                settings: suggestionSettings, runtimeModel: runtimeModel, memoryController: memoryController,
                tuner: performanceTuner
            )
        )
        systemLoadMonitor.modelNeeds = Self.modelNeeds(
            controller: systemLoadFallbackController, runtimeModel: runtimeModel
        )
        self.systemLoadFallbackController = systemLoadFallbackController
        router.onAppleLanguageUnsupported = { [weak systemLoadFallbackController] in
            systemLoadFallbackController?.noteAppleLanguageUnsupported()
        }
        self.translationPreferences = translationPreferences
        self.translationCoordinator = translationCoordinator
        self.answerCoordinator = answerCoordinator
        self.rewritePreferences = rewritePreferences
        self.rewriteCredentials = rewriteCredentials
        self.selectionRewriteCoordinator = selectionRewriteCoordinator
        self.selectionTranslationCoordinator = selectionTranslationCoordinator
        self.settingsCoordinator = settingsCoordinator
        self.activationIndicatorController = activationIndicatorController
        self.windowFeatureOverrides = windowFeatureOverrides
        self.fieldScopeMenuController = FieldScopeMenuController()
        self.focusDebugOverlayController = CotabbyDebugOptions.areOverlaysAvailable
            ? FocusDebugOverlayController()
            : nil

        // Recording reads every focus snapshot; the store ignores them unless recording is on and
        // the text changed. Cotabby's own gates (globally on, not paused, app not disabled) decide
        // where recording may happen, so history is only collected where Cotabby is active.
        focusModel.$snapshot
            .sink { [weak typingHistoryStore, weak suggestionSettings] snapshot in
                guard let typingHistoryStore, let suggestionSettings else { return }
                typingHistoryStore.observe(snapshot) {
                    let settings = suggestionSettings.snapshot
                    return settings.isGloballyEnabled && !settings.isTemporarilyPaused
                        && !(snapshot.bundleIdentifier.map(settings.disabledAppBundleIdentifiers.contains) ?? false)
                }
            }
            .store(in: &cancellables)

        // A stored "local" Rewrite choice is migrated only on a definitive Apple Intelligence answer;
        // right after login the model is often "still preparing", so keep listening for it.
        foundationModelAvailabilityService.$state
            .sink { [weak rewritePreferences] state in rewritePreferences?.noteAppleIntelligence(state) }
            .store(in: &cancellables)

        // Update the AX polling timer whenever the user changes the poll interval setting.
        suggestionSettings.$focusPollIntervalMilliseconds
            .removeDuplicates()
            .sink { [weak focusModel] milliseconds in
                focusModel?.updatePollInterval(milliseconds: milliseconds)
            }
            .store(in: &cancellables)

        // Key code changes reach InputMonitor through closures that read from the model
        // at event time (set above), so no Combine subscription is needed here.

        // The global-toggle hotkey is the exception: its tap is install-on-demand so a user who
        // never binds it pays zero per-keystroke cost. Install/uninstall whenever the binding
        // crosses the unbound/bound boundary or when the key code itself changes.
        suggestionSettings.$globalToggleKeyCode
            .removeDuplicates()
            .sink { [weak inputMonitor] _ in
                inputMonitor?.refreshToggleTap()
            }
            .store(in: &cancellables)

        observePowerSourceProfileSwitching()
        observeMemoryEngine()
        observeOpenAICompatibleSelection()
    }

    /// Applies the user's per-power-source profile (engine + model) whenever anything that could
    /// change the right answer changes: the power source, the feature toggle, either profile, or the
    /// installed-model list (so a profile referencing a still-loading model is honored once it
    /// appears). The apply step is idempotent (`selectEngine`/`selectModel` no-op when already
    /// current), so the redundant values `@Published` replays on subscription are harmless.
    /// Extracted from `init` to keep the initializer's complexity bounded.
    /// Memory sources sync once the engine is running and every 15 minutes on AC after that;
    /// nothing runs while memory is off.
    private func observeMemoryEngine() {
        memoryController.$state
            .map { $0 == .running }
            .removeDuplicates()
            .sink { [weak self, weak memoryControl] running in
                guard let memoryControl else { return }
                let historySync = memoryControl.historySync
                if running {
                    historySync.refreshReadiness()
                    historySync.startPeriodicSync()
                } else {
                    historySync.stopPeriodicSync()
                }
                Task { await self?.memoryRetriever.reloadSources() }
            }
            .store(in: &cancellables)
        // Whenever the pane (or the popup) reloads the source list, the retriever's app -> sources
        // map follows, so switching a source on or off takes effect on the next suggestion.
        memoryControl.$sources
            .sink { [weak memoryRetriever] sources in
                guard !sources.isEmpty else { return }
                memoryRetriever?.updateSources(sources)
            }
            .store(in: &cancellables)
    }

    private func observePowerSourceProfileSwitching() {
        let triggers: [AnyPublisher<Void, Never>] = [
            powerSourceMonitor.$isPluggedIn.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$isPowerBasedModelSwitchingEnabled.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$batteryEngine.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$batteryModelFilename.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$batteryEndpointModelName.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$pluggedInEngine.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$pluggedInModelFilename.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$pluggedInEndpointModelName.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$batteryMLXModelID.map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$pluggedInMLXModelID.map { _ in () }.eraseToAnyPublisher(),
            runtimeModel.$availableModels.map { _ in () }.eraseToAnyPublisher()
        ]

        Publishers.MergeMany(triggers)
            .sink { [weak self] _ in
                guard let self else {
                    return
                }

                Self.applyPowerProfile(
                    isPluggedIn: self.powerSourceMonitor.isPluggedIn,
                    runtimeModel: self.runtimeModel,
                    suggestionSettings: self.suggestionSettings,
                    availability: self.foundationModelAvailabilityService
                )
            }
            .store(in: &cancellables)
    }

    /// The fallback's three override entry points, and the tuner as the home of its status line.
    /// Each entry point is effective-only: none writes a saved setting.
    private static func systemLoadFallbackTargets(
        settings: SuggestionSettingsModel,
        runtimeModel: RuntimeBootstrapModel,
        memoryController: MemoryEngineController,
        tuner: PerformanceTuner
    ) -> SystemLoadFallbackController.Targets {
        SystemLoadFallbackController.Targets(
            setEngineOverride: { [weak settings] engine in settings?.setEngineOverride(engine) },
            applyRuntime: { [weak runtimeModel] model, suspendReason in
                runtimeModel?.applySystemLoadOverride(modelFilename: model, suspendReason: suspendReason)
            },
            setMemorySuspension: { [weak memoryController] reason in
                if let reason { memoryController?.suspend(reason: reason) } else { memoryController?.resume() }
            },
            publishStatus: { [weak tuner] status, reason in tuner?.setSystemLoad(status: status, reason: reason) },
            isModelLoadable: { [weak runtimeModel] filename in
                runtimeModel?.availableModels.contains { $0.filename == filename } ?? false
            }
        )
    }

    /// What the load monitor compares available memory against when deciding whether to recover:
    /// the bytes the user's model still needs on top of the one held or being loaded now. The sizes come from
    /// the fallback's latest inputs, so files are not measured again on each sample.
    private static func modelNeeds(
        controller: SystemLoadFallbackController,
        runtimeModel: RuntimeBootstrapModel
    ) -> @MainActor () -> SystemLoadModelNeeds {
        { [weak controller, weak runtimeModel] in
            guard let input = controller?.lastInput, let runtimeModel else { return .nothing }
            return SystemLoadFallbackPolicy.modelNeeds(
                for: input, residentModelFilename: runtimeModel.residentOrLoadingModelFilename
            )
        }
    }

    /// Turns load sampling on whenever tuning is on and off whenever it is off, so a user with tuning
    /// off pays no syscall at all, and tells the monitor when Cotabby's own models load. Called by `AppDelegate` at launch (never in the XCTest host, so
    /// tests do not sample the machine running them).
    func startSystemLoadMonitoring() {
        suggestionSettings.$performanceTuningMode
            .map { $0 != .off }
            .removeDuplicates()
            .sink { [weak systemLoadMonitor] active in systemLoadMonitor?.setActive(active) }
            .store(in: &cancellables)
        // Cotabby's own model loads, the local llama model and memory's embedding model, as one
        // signal: while either loads, and for a settling time after, the memory pressure the load
        // causes is its own cost, not a reason to unload what it just loaded. The two states are
        // the ones the runtime and the memory controller already publish for the UI, so no new
        // plumbing reaches into either. `@Published` emits the new value before the property
        // changes, which is all this reads.
        Publishers.CombineLatest(
            runtimeModel.$state.map(\.isLoadingModel),
            memoryController.$state.map { $0 == .starting }
        )
        .map { llamaLoading, embeddingLoading in llamaLoading || embeddingLoading }
        .removeDuplicates()
        .sink { [weak systemLoadMonitor] loading in systemLoadMonitor?.noteOwnModelLoad(inProgress: loading) }
        .store(in: &cancellables)
    }

    /// Whether Cotabby is on where focus is, by exactly the rules suggestions use
    /// (`SuggestionAvailabilityEvaluator`): globally on, not paused, not turned off by Low Power
    /// Mode, and not disabled for the app, the site or terminals. Answers follow the same switches.
    /// The app list is the plain one: a field-icon window choice for autocomplete is autocomplete's;
    /// answers have their own row (`AnswerCoordinator`).
    private static func isCotabbyOn(
        at snapshot: FocusSnapshot, settings model: SuggestionSettingsModel?, lowPowerModeMonitor: LowPowerModeMonitor?,
        permissionManager: PermissionManager?
    ) -> Bool {
        guard let settings = model?.snapshot, let permissionManager else { return false }
        return SuggestionAvailabilityEvaluator.disabledReason(
            globallyEnabled: settings.isGloballyEnabled,
            temporarilyPaused: settings.isTemporarilyPaused,
            isLowPowerModeActive: lowPowerModeMonitor?.isLowPowerModeEnabled ?? false,
            isLowPowerModeAutoDisableEnabled: settings.isLowPowerModeAutoDisableEnabled,
            disabledAppBundleIdentifiers: settings.disabledAppBundleIdentifiers,
            disabledDomains: PerDomainDisableSettings.disabledDomains(),
            suggestInIntegratedTerminals: settings.suggestInIntegratedTerminals,
            inputMonitoringGranted: permissionManager.inputMonitoringGranted,
            focusSnapshot: snapshot,
            checkCapability: false
        ) == nil
    }

    /// Switches the active engine (and, for Open Source, the model) to the profile configured for the
    /// current power source. Does nothing when the feature is off. Apple Intelligence is applied only
    /// when actually available, so a configured-but-unavailable profile never strands the user on a
    /// dead engine; the Open Source branch reloads the model only when it is installed and not already
    /// selected, so the sole side effect is a deliberate reload on a real change.
    private static func applyPowerProfile(
        isPluggedIn: Bool,
        runtimeModel: RuntimeBootstrapModel,
        suggestionSettings: SuggestionSettingsModel,
        availability: FoundationModelAvailabilityService
    ) {
        guard suggestionSettings.isPowerBasedModelSwitchingEnabled else {
            return
        }

        let profile = isPluggedIn ? suggestionSettings.pluggedInProfile : suggestionSettings.batteryProfile

        switch profile {
        case .appleIntelligence:
            guard availability.isAvailable else {
                return
            }

            suggestionSettings.selectEngine(.appleIntelligence)

        case .llama(let filename):
            suggestionSettings.selectEngine(.llamaOpenSource)

            guard !filename.isEmpty,
                  runtimeModel.availableModels.contains(where: { $0.filename == filename }),
                  runtimeModel.selectedModelFilename != filename else {
                return
            }

            Task {
                await runtimeModel.selectModel(filename)
            }
        case .openAICompatible(let modelName):
            guard !modelName.isEmpty else { return }
            suggestionSettings.setOpenAICompatibleModelName(modelName)
            suggestionSettings.selectEngine(.openAICompatible)
        case .mlx(let modelID):
            guard !modelID.isEmpty else { return }
            suggestionSettings.setMLXModelID(modelID)
            suggestionSettings.selectEngine(.mlx)
        }
    }

    /// Autocomplete's endpoint as the Local Endpoint rewrite provider reads it per rewrite. A torn
    /// down settings model reads as "not configured" (the provider maps any throw to that).
    private static func endpointConfiguration(
        of settings: SuggestionSettingsModel?
    ) throws -> OpenAICompatibleEndpointConfiguration {
        guard let settings else { throw OpenAICompatibleEndpointError.emptyModelName }
        return try settings.openAICompatibleConfiguration
    }

    /// Connect once when the endpoint engine becomes active. Only server identity and credentials
    /// invalidate discovery: the selected model and generation route do not affect `GET /models`,
    /// so changing either must keep the catalog and connected status alive. Settings still owns
    /// explicit Connect/Return refreshes and avoids network traffic per keystroke.
    private func observeOpenAICompatibleSelection() {
        suggestionSettings.$selectedEngine
            .removeDuplicates()
            .sink { [weak self] engine in
                guard engine == .openAICompatible, let self else { return }
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        let configuration = try self.suggestionSettings.openAICompatibleConfiguration
                        let apiKey = try self.suggestionSettings.openAICompatibleAPIKey()
                        await self.openAICompatibleConnectionModel.refresh(
                            configuration: configuration,
                            apiKey: apiKey
                        )
                    } catch {
                        self.openAICompatibleConnectionModel.invalidate()
                    }
                }
            }
            .store(in: &cancellables)

        let configurationChanges: [AnyPublisher<Void, Never>] = [
            suggestionSettings.$openAICompatibleBaseURL.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            suggestionSettings.$endpointCredentialRevision.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ]

        Publishers.MergeMany(configurationChanges)
            .sink { [weak self] _ in
                guard let self, self.suggestionSettings.selectedEngine == .openAICompatible else { return }
                self.openAICompatibleConnectionModel.invalidate()
            }
            .store(in: &cancellables)
    }

    /// Starts MLX housekeeping once services start; never inside the XCTest host, where a stored
    /// MLX selection must not launch Python. Order matters: a server orphaned by an earlier crash
    /// is stopped before the toolchain check and cache scan, whose results then drive the server.
    func startMLXEngine() {
        Task { [weak self] in
            guard let self else { return }
            await self.mlxServerManager.cleanUpOrphan()
            await self.mlxRewriteServer.manager.cleanUpOrphan()
            await self.mlxToolchainProvisioner.rescan(models: self.mlxModelDownloader)
        }
        observeMLXEngine()
    }

    private func observeMLXEngine() {
        // The toolchain's Python decides which architectures count as usable, so rescan the
        // cache whenever a different install becomes ready (or goes away).
        mlxToolchainProvisioner.$state
            .map(\.toolchain)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] toolchain in
                guard let self else { return }
                Task { await self.mlxModelDownloader.refreshCache(toolchain: toolchain) }
            }
            .store(in: &cancellables)

        // Switching to MLX re-detects, so a toolchain or model changed by another tool since
        // launch is noticed before the desire is resolved from stale state.
        suggestionSettings.$selectedEngine
            .removeDuplicates()
            .dropFirst() // the launch value is covered by startMLXEngine's own rescan
            .filter { $0 == .mlx }
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await self.mlxToolchainProvisioner.rescan(models: self.mlxModelDownloader) }
            }
            .store(in: &cancellables)

        // Choosing MLX with no model picks a downloaded one, preferring the curated list.
        Publishers.CombineLatest(suggestionSettings.$selectedEngine, mlxModelDownloader.$cachedModels)
            .sink { [weak self] engine, cached in
                guard let self, engine == .mlx, self.suggestionSettings.mlxModelID.isEmpty,
                      let cached, let pick = MLXModelCatalog.defaultSelection(cached: cached)
                else { return }
                self.suggestionSettings.setMLXModelID(pick.value)
            }
            .store(in: &cancellables)

        // The on-demand rewrite server serves autocomplete's MLX model, and only while autocomplete
        // is not on MLX (otherwise rewrites share autocomplete's server). Stop it whenever what it
        // is for changes: Rewrite moving to or from MLX, autocomplete moving to or from MLX, or
        // that model (the next rewrite restarts it).
        Publishers.CombineLatest3(
            rewritePreferences.$preferences.map(\.provider),
            suggestionSettings.$selectedEngine,
            suggestionSettings.$mlxModelID
        )
        .map { provider, engine, model in
            (RewriteProviderResolver.usesMLX(provider, autocompleteEngine: engine), engine == .mlx, model)
        }
        .removeDuplicates { $0 == $1 }
        .dropFirst()
        .sink { [weak self] _ in
            guard let self else { return }
            Task { await self.mlxRewriteServer.stop() }
        }
        .store(in: &cancellables)

        // One pure decision from every input; each change is applied in order, so a quick
        // engine switch and switch-back cannot reach the manager out of order.
        Publishers.CombineLatest4(
            suggestionSettings.$selectedEngine,
            suggestionSettings.$mlxModelID,
            suggestionSettings.$mlxPromptCacheBytes,
            Publishers.CombineLatest3(
                mlxToolchainProvisioner.$state, mlxModelDownloader.$cachedModels, mlxModelDownloader.$rejectedModels)
        )
        .map { engine, modelID, cacheBytes, toolchainAndCache in
            MLXServerDesireResolver.desire(for: .init(
                engine: engine,
                isAppleSilicon: MLXHardware.isAppleSilicon,
                toolchain: toolchainAndCache.0,
                modelID: modelID,
                cachedModels: toolchainAndCache.1,
                promptCacheBytes: cacheBytes,
                rejectedModels: toolchainAndCache.2
            ))
        }
        .removeDuplicates()
        .sink { [weak self] desire in
            guard let self else { return }
            let previous = self.mlxApplyChain
            self.mlxApplyChain = Task { [weak self] in
                await previous?.value
                // Rewrite's on-demand server runs this same MLX model, and only while autocomplete
                // is not on MLX. Before autocomplete's server starts, wait for that one to stop
                // (after a rewrite still streaming on it), so the weights are never loaded twice.
                if case .running = desire { await self?.mlxRewriteServer.stop() }
                await self?.mlxServerManager.apply(desire)
            }
        }
        .store(in: &cancellables)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
