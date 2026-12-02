import Combine
import Foundation
import Logging

/// Owns the user's typing history: its preferences, the encrypted archive, recording new typing, and
/// the search structures that turn history into prompt examples and phrase shortcuts.
///
/// Ownership: built once by `CotabbyAppEnvironment` and kept for the app's lifetime. The suggestion
/// coordinator and the phrase engine read it through `SuggestionHistoryProviding`; the Context
/// settings pane observes it directly (`@ObservedObject`) for its toggles, counts, Import, and
/// Delete All. Its preferences live here rather than in `SuggestionSettingsModel` because they only
/// matter to this subsystem, and keeping them together keeps Delete All and the recording gate in
/// one place.
///
/// Concurrency: everything mutable is `@MainActor`. Expensive work runs on detached tasks against
/// value copies: decrypting and encrypting the archive (`TypingHistoryVault`) and building the index
/// and phrase table. A full build reads every record, so it runs only at launch, after an import, and
/// once more than `maximumPatchedRecords` records changed since the last one, one at a time
/// (`TypingHistoryRebuildSchedule`). Leaving a field instead patches the last full build with the
/// records changed since, which costs milliseconds. Each build and patch carries a generation
/// number so one started before Delete All (or before a newer full build) is discarded.
@MainActor
final class TypingHistoryStore: ObservableObject, SuggestionHistoryProviding {
    enum Status: Equatable {
        case loading
        case ready
        /// The archive exists but could not be opened. Recording and import stay off so the
        /// unreadable file is never overwritten with a smaller one.
        case unavailable(String)
    }

    @Published private(set) var preferences: TypingHistoryPreferences
    @Published private(set) var recordCount = 0
    /// Entries per app, for the Apps settings list and its per-app Delete.
    @Published private(set) var recordCountsByApp: [String: Int] = [:]
    @Published private(set) var status: Status = .loading
    @Published private(set) var isImporting = false
    @Published private(set) var lastImportMessage: String?

    /// Oldest records are dropped past this many. Retrieval and the phrase table stay small enough
    /// to rebuild in a second or two, and very old writing says little about how the user writes now.
    static let maximumRecords = 20_000
    /// Fields with less text than this are not worth keeping ("ok", a search term).
    static let minimumRecordedCharacters = 20

    private let vault: TypingHistoryVault
    /// Every write and delete goes through this so a deletion can never be undone by a save that
    /// was already running (see `TypingHistoryWriter`).
    private let writer: TypingHistoryWriter
    /// Bumped by Delete All. Work that started before a deletion (a load, an import, a save)
    /// compares its captured value and discards its result instead of restoring deleted history.
    private var persistenceGeneration = 0
    /// Numbers each captured save so an older snapshot can never overwrite a newer one.
    private var saveSequence = 0
    private let userDefaults: UserDefaults
    private var records: [TypingHistoryRecord] = []
    /// Built together from one snapshot of `records` and replaced together, so examples and phrase
    /// shortcuts never describe two different versions of the history. Nil until the first build
    /// finishes and after Delete All. Either `base` itself or `base` patched with later changes.
    private var search: SearchStructures?
    /// The latest full build, and the version of each record it was built from: a patch takes
    /// those versions back out before adding the current ones.
    private var base: (search: SearchStructures, records: [UUID: TypingHistoryRecord])?
    /// Records added, edited, or removed since `base` was built: what the next patch covers.
    private var changedSinceBase: Set<UUID> = []
    /// Changes since the full build in flight took its snapshot; they become `changedSinceBase`
    /// when it lands. Nil while no full build runs.
    private var changedSinceRebuildStarted: Set<UUID>?
    /// The record left out of the latest build or patch because it was being typed in; once focus
    /// leaves it, it is patched back in even if it did not change.
    private var recordLeftOutOfSearch: UUID?
    /// Bumped whenever `search` is replaced or dropped, so a background patch that started earlier
    /// (from an older base, or from records since removed) is discarded instead of published.
    private var searchVersion = 0
    /// One patch at a time; a request meanwhile runs one more when it ends.
    private var isPatching = false
    private var isPatchOwed = false
    /// Past this many changed records a full build replaces the patch. A patch re-reads every
    /// changed record on each field switch, so it must stay small; at the measured rate (about 15
    /// new records an hour of steady writing) this is a full build every several hours.
    static let maximumPatchedRecords = 128
    private var rebuildGeneration = 0
    /// When to rebuild: never two at once, a burst of field switches folded into one.
    private var rebuildSchedule: TypingHistoryRebuildSchedule
    /// The one pending wake-up for a debounced rebuild, replaced whenever the deadline moves.
    private var rebuildWakeTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    /// True from scheduling a background save until its delay ends (or it is cancelled). Changes in
    /// that window ride along with it, because it snapshots the records only when it wakes.
    private var isSaveScheduled = false
    /// How long after the first unsaved change a background save runs; injectable so tests need not
    /// wait. Every save rewrites the whole archive (tens of megabytes when full), so it is not
    /// moved by later changes: steady typing saves at most once per delay instead of once per pause.
    /// The termination `flush()` writes whatever is left, so only a crash or a forced kill can lose
    /// changes, at most this delay's worth.
    private let saveDelayNanoseconds: UInt64
    private var activeRecording: ActiveRecording?
    /// Recently finished fields, by field key. When the user returns to one (or Accessibility
    /// briefly reported it unsupported), recording resumes into the same record instead of
    /// starting a duplicate of the same text.
    private var recentRecordings: [String: ActiveRecording] = [:]
    private static let maximumRecentRecordings = 64
    /// How much of a field's opening must match for a returning field to count as the same document.
    private static let sameDocumentOpeningLength = 40
    /// The ranked examples (best first, up to `stickyExampleRankLimit`) for the current query.
    private var exampleCache: (key: String, examples: [String])?
    /// The examples most recently handed to a prompt, per field, so a new ranking that still rates
    /// them highly keeps the prompt (and its KV cache) unchanged. Cleared with `exampleCache`.
    private var shownExamples: (fieldKey: UInt64, examples: [String])?

    nonisolated private struct SearchStructures: Sendable {
        let index: TypingHistoryIndex
        let phrases: TypingHistoryPhrasePredictor

        /// This build with `adding` (current versions) in and `removing` (the versions it was built
        /// from) out. Shares the build's tables; only the changed records are read.
        func patched(adding: [TypingHistoryRecord], removing: [TypingHistoryRecord]) -> SearchStructures {
            SearchStructures(
                index: index.patched(adding: adding, removing: Set(removing.map(\.id)).union(adding.map(\.id))),
                phrases: phrases.patched(adding: adding, removing: removing)
            )
        }
    }

    /// The field being typed in right now. Its raw text is kept here and only scrubbed and copied
    /// into `records` when saving or when focus moves on, so recording costs a string comparison
    /// per keystroke rather than a regex pass over the whole field.
    private struct ActiveRecording {
        let fieldKey: String
        let recordID: UUID
        let bundleIdentifier: String
        let domain: String?
        let createdAt: Date
        var rawText: String
        /// Characters before the caret in `rawText` at the latest capture.
        var rawTypedLength: Int
    }

    private enum DefaultsKey {
        static let isUsingHistory = "cotabbyTypingHistoryEnabled"
        static let isRecording = "cotabbyTypingHistoryRecordingEnabled"
        static let excludedBundleIdentifiers = "cotabbyTypingHistoryExcludedApps"
    }

    init(
        vault: TypingHistoryVault = .standard(),
        userDefaults: UserDefaults = .standard,
        loadsArchive: Bool = true,
        saveDelayNanoseconds: UInt64 = 30_000_000_000,
        rebuildDebounce: Duration = .milliseconds(2_500)
    ) {
        self.vault = vault
        self.writer = TypingHistoryWriter(vault: vault)
        self.userDefaults = userDefaults
        self.saveDelayNanoseconds = saveDelayNanoseconds
        // The cap keeps steady field switching from postponing new history indefinitely.
        rebuildSchedule = TypingHistoryRebuildSchedule(debounce: rebuildDebounce, maximumDelay: .seconds(20))
        preferences = TypingHistoryPreferences(
            isUsingHistory: userDefaults.object(forKey: DefaultsKey.isUsingHistory) as? Bool
                ?? TypingHistoryPreferences.defaults.isUsingHistory,
            isRecording: userDefaults.object(forKey: DefaultsKey.isRecording) as? Bool
                ?? TypingHistoryPreferences.defaults.isRecording,
            excludedBundleIdentifiers: userDefaults.stringArray(forKey: DefaultsKey.excludedBundleIdentifiers) ?? []
        )
        if loadsArchive {
            Task { await loadArchive() }
        } else {
            status = .ready
        }
    }

    // MARK: - Preferences

    func setUsingHistory(_ enabled: Bool) {
        guard preferences.isUsingHistory != enabled else { return }
        preferences.isUsingHistory = enabled
        userDefaults.set(enabled, forKey: DefaultsKey.isUsingHistory)
        invalidateExamples()
    }

    func setRecording(_ enabled: Bool) {
        guard preferences.isRecording != enabled else { return }
        preferences.isRecording = enabled
        userDefaults.set(enabled, forKey: DefaultsKey.isRecording)
        if !enabled { finishActiveRecording() }
    }

    func setExcluded(_ bundleIdentifier: String, excluded: Bool) {
        var identifiers = preferences.excludedBundleIdentifiers.filter { $0 != bundleIdentifier }
        if excluded { identifiers.append(bundleIdentifier) }
        identifiers.sort()
        guard identifiers != preferences.excludedBundleIdentifiers else { return }
        preferences.excludedBundleIdentifiers = identifiers
        userDefaults.set(identifiers, forKey: DefaultsKey.excludedBundleIdentifiers)
        if excluded, activeRecording?.bundleIdentifier == bundleIdentifier {
            // Excluding an app mid-field discards that field's unsaved text instead of keeping it.
            activeRecording = nil
            recentRecordings = recentRecordings.filter { $0.value.bundleIdentifier != bundleIdentifier }
        }
    }

    // MARK: - Loading, saving, rebuilding

    func loadArchive() async {
        let vault = vault
        let generation = persistenceGeneration
        do {
            let loaded = try await Task.detached(priority: .utility) { try vault.load() }.value
            // Delete All ran while the archive was decrypting: the loaded records are gone now.
            guard generation == persistenceGeneration else { return }
            records = loaded
            refreshCounts()
            status = .ready
            // Nothing is searchable until this first build, so it does not wait.
            requestRebuild(.immediate)
        } catch {
            status = .unavailable("Typing history couldn't be opened, so it's paused to avoid overwriting it.")
            CotabbyLogger.app.error("Typing history archive could not be loaded: \(error)")
        }
    }

    /// Writes immediately, on the calling (main) thread. Used at termination, when there is no time
    /// left for a debounced background save.
    func flush() {
        guard status == .ready else { return }
        cancelScheduledSave()
        materializeActiveRecording()
        saveSequence += 1
        do {
            try writer.save(records, generation: persistenceGeneration, sequence: saveSequence)
        } catch {
            CotabbyLogger.app.error("Typing history could not be saved: \(error)")
        }
    }

    private func scheduleSave() {
        guard status == .ready, !isSaveScheduled else { return }
        isSaveScheduled = true
        let delay = saveDelayNanoseconds
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            // Cancelled by `flush()` or Delete All, which clear `isSaveScheduled` themselves; doing
            // it here too could clear the flag of a save scheduled after the cancellation.
            guard let self, !Task.isCancelled else { return }
            self.isSaveScheduled = false
            self.materializeActiveRecording()
            self.saveSequence += 1
            let snapshot = self.records
            let writer = self.writer
            let generation = self.persistenceGeneration
            let sequence = self.saveSequence
            do {
                try await Task.detached(priority: .utility) {
                    try writer.save(snapshot, generation: generation, sequence: sequence)
                }.value
            } catch {
                CotabbyLogger.app.error("Typing history could not be saved: \(error)")
            }
        }
    }

    /// Stops a background save that has not started writing yet.
    private func cancelScheduledSave() {
        saveTask?.cancel()
        isSaveScheduled = false
    }

    /// Asks for the index and phrase table to be rebuilt; `rebuildSchedule` decides when.
    private func requestRebuild(_ urgency: TypingHistoryRebuildSchedule.Urgency) {
        apply(rebuildSchedule.request(urgency, now: .now))
    }

    private func apply(_ decision: TypingHistoryRebuildSchedule.Decision) {
        switch decision {
        case .none:
            break
        case .wake(let instant):
            rebuildWakeTask?.cancel()
            // `Task { }` here inherits the main actor, so the schedule is only touched there.
            rebuildWakeTask = Task { [weak self] in
                try? await Task.sleep(until: instant, clock: .continuous)
                guard let self, !Task.isCancelled else { return }
                self.apply(self.rebuildSchedule.wake(now: .now))
            }
        case .startRebuild(let coalescedRequests):
            rebuildWakeTask?.cancel()
            rebuildWakeTask = nil
            startRebuild(coalescedRequests: coalescedRequests)
        }
    }

    /// Rebuilds the index and phrase table off the main actor from a copy of the records as they
    /// are now. The field being typed in is left out so the user's unfinished draft never becomes
    /// its own example. When the build ends the schedule hears of it, and starts the one follow-up
    /// that requests made meanwhile are owed; what changed while it ran is then patched on top.
    private func startRebuild(coalescedRequests: Int) {
        rebuildGeneration += 1
        let generation = rebuildGeneration
        let activeID = activeRecording?.recordID
        let snapshot = records.filter { $0.id != activeID }
        // The field left out has to come back in by a patch once focus leaves it.
        changedSinceRebuildStarted = activeID.map { [$0] } ?? []
        recordLeftOutOfSearch = activeID
        Task { [weak self] in
            let (built, baseRecords, indexDuration, phrasesDuration) = await Task.detached(priority: .utility) {
                let clock = ContinuousClock()
                let indexStart = clock.now
                let index = TypingHistoryIndex(records: snapshot)
                let phrasesStart = clock.now
                let phrases = TypingHistoryPhrasePredictor(records: snapshot)
                let phrasesEnd = clock.now
                // Duplicate IDs should not exist; if they ever do, keep one rather than trap.
                let baseRecords = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { _, later in later })
                return (
                    SearchStructures(index: index, phrases: phrases), baseRecords,
                    phrasesStart - indexStart, phrasesEnd - phrasesStart
                )
            }.value
            guard let self else { return }
            // Delete All, or a removal that had to be searchable at once, ran while this was
            // building: its snapshot holds records that are gone.
            let isCurrent = generation == self.rebuildGeneration
            if isCurrent {
                self.base = (built, baseRecords)
                self.changedSinceBase = self.changedSinceRebuildStarted ?? []
                self.changedSinceRebuildStarted = nil
                self.publish(built)
            }
            CotabbyLogger.app.debug("Typing history search rebuilt", metadata: [
                "stage": .string("history-rebuild"),
                "records": .stringConvertible(snapshot.count),
                "index_ms": .stringConvertible(Self.milliseconds(indexDuration)),
                "phrases_ms": .stringConvertible(Self.milliseconds(phrasesDuration)),
                "coalesced_requests": .stringConvertible(coalescedRequests),
                "discarded": .stringConvertible(!isCurrent)
            ])
            self.apply(self.rebuildSchedule.rebuildFinished(now: .now))
            if isCurrent, !self.changedSinceBase.isEmpty {
                self.refreshSearch(.debounced)
            }
        }
    }

    private func publish(_ structures: SearchStructures?) {
        search = structures
        searchVersion += 1
        invalidateExamples()
    }

    private func invalidateExamples() {
        exampleCache = nil
        shownExamples = nil
    }

    /// Takes records that were just removed out of search before returning, for writing the user
    /// asked to forget. Waiting for a background patch or build would leave it searchable
    /// meanwhile, and a full build already in flight took its snapshot while the records were still
    /// there, so that build is discarded, as Delete All does, and run again. A removal too large to
    /// patch at once turns search off until the new full build lands.
    private func removeFromSearchNow() {
        if changedSinceRebuildStarted != nil {
            rebuildGeneration += 1
            changedSinceRebuildStarted = nil
            requestRebuild(.immediate)
        }
        guard changedSinceBase.count <= Self.maximumPatchedRecords else {
            publish(nil)
            requestRebuild(.immediate)
            return
        }
        guard let inputs = patchInputs() else { return }
        publish(inputs.patched())
    }

    /// What a patch of the last full build needs: the records changed since in their current
    /// versions (the field being typed in left out, as in a full build) and in the versions the
    /// build read. Nil before the first full build.
    private func patchInputs() -> PatchInputs? {
        guard let base else { return nil }
        let activeID = activeRecording?.recordID
        recordLeftOutOfSearch = activeID
        var changed = changedSinceBase
        if let activeID { changed.insert(activeID) }
        let adding = records.filter { changed.contains($0.id) && $0.id != activeID }
        let removing = changed.compactMap { base.records[$0] }
        return PatchInputs(base: base.search, adding: adding, removing: removing)
    }

    nonisolated private struct PatchInputs: Sendable {
        let base: SearchStructures
        let adding: [TypingHistoryRecord]
        let removing: [TypingHistoryRecord]

        func patched() -> SearchStructures {
            base.patched(adding: adding, removing: removing)
        }
    }

    /// Notes that a record was added, edited, or removed, for the next patch.
    private func markChanged(_ recordID: UUID) {
        changedSinceBase.insert(recordID)
        changedSinceRebuildStarted?.insert(recordID)
    }

    /// Makes the latest changes searchable: a patch over the last full build when that is small,
    /// otherwise a full build (`urgency` says how soon).
    private func refreshSearch(_ urgency: TypingHistoryRebuildSchedule.Urgency) {
        // A full build in flight lands with a patch of whatever changed while it ran.
        guard changedSinceRebuildStarted == nil else { return }
        guard base != nil, changedSinceBase.count <= Self.maximumPatchedRecords else {
            requestRebuild(urgency)
            return
        }
        guard !isPatching else {
            isPatchOwed = true
            return
        }
        startPatch()
    }

    /// Layers every record changed since the last full build over it, off the main actor. The
    /// field being typed in is left out, as in a full build. Replaces any earlier patch.
    private func startPatch() {
        guard let inputs = patchInputs() else { return }
        isPatching = true
        let version = searchVersion
        Task { [weak self] in
            let (patched, duration) = await Task.detached(priority: .utility) {
                let clock = ContinuousClock()
                let start = clock.now
                let patched = inputs.patched()
                return (patched, clock.now - start)
            }.value
            guard let self else { return }
            self.isPatching = false
            // Delete All, a newer full build, or a removal patched in at once replaced the search
            // this patch was made from.
            let isCurrent = version == self.searchVersion
            if isCurrent {
                self.publish(patched)
            }
            CotabbyLogger.app.debug("Typing history search patched", metadata: [
                "stage": .string("history-patch"),
                "added": .stringConvertible(inputs.adding.count),
                "removed": .stringConvertible(inputs.removing.count),
                "patch_ms": .stringConvertible(Self.milliseconds(duration)),
                "discarded": .stringConvertible(!isCurrent)
            ])
            if self.isPatchOwed {
                self.isPatchOwed = false
                self.refreshSearch(.debounced)
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1_000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: - Recording

    /// Called for every focus snapshot. Cheap unless the field's text changed.
    ///
    /// `isAllowed` carries Cotabby's own gates (globally on, not paused, app not disabled), so
    /// history is only ever recorded where Cotabby itself is active. It is a closure because it
    /// builds a settings snapshot, and this runs on every focus poll: it is only evaluated once
    /// recording is on. Secure fields never reach here as supported, and are checked again below.
    func observe(_ snapshot: FocusSnapshot, isAllowed: () -> Bool) {
        guard status == .ready, preferences.isRecording,
              case .supported = snapshot.capability,
              let input = snapshot.context, !input.isSecure,
              !Self.isTerminal(input),
              !preferences.excludedBundleIdentifiers.contains(input.bundleIdentifier)
        else {
            finishActiveRecording()
            return
        }

        // The focus sequence is left out on purpose: leaving a field and coming back starts a new
        // focus session, but it is the same document and should stay one record.
        let fieldKey = "\(input.bundleIdentifier)|\(input.processIdentifier)|\(input.elementIdentifier)"
        let text = input.precedingText + input.trailingText
        // Unchanged text in the same field is the common case on a 50 ms poll; answer it before
        // building the settings snapshot `isAllowed` needs.
        if activeRecording?.fieldKey == fieldKey, activeRecording?.rawText == text { return }
        guard isAllowed() else {
            finishActiveRecording()
            return
        }

        if activeRecording?.fieldKey != fieldKey {
            finishActiveRecording()
            activeRecording = resumedRecording(fieldKey: fieldKey, text: text, typedLength: input.precedingText.count)
                ?? ActiveRecording(
                    fieldKey: fieldKey,
                    recordID: UUID(),
                    bundleIdentifier: input.bundleIdentifier,
                    domain: SurfaceContextComposer.registrableDomain(from: input.focusedURLString),
                    createdAt: Date(),
                    rawText: text,
                    rawTypedLength: input.precedingText.count
                )
            return
        }
        activeRecording?.rawText = text
        activeRecording?.rawTypedLength = input.precedingText.count
        scheduleSave()
    }

    /// Terminals are never recorded: their text is shell commands and output, where secrets are
    /// common and nothing is the user's prose.
    private static func isTerminal(_ input: FocusedInputSnapshot) -> Bool {
        input.isIntegratedTerminal || AppSurfaceClassifier.classify(bundleIdentifier: input.bundleIdentifier) == .terminal
    }

    /// Continues the record of a recently finished field when the user comes back to it. The text
    /// must still start the same way: Accessibility element identifiers can be reused by a
    /// different field, and resuming into the wrong record would overwrite its text.
    private func resumedRecording(fieldKey: String, text: String, typedLength: Int) -> ActiveRecording? {
        guard var recent = recentRecordings[fieldKey] else { return nil }
        let opening = recent.rawText.prefix(Self.sameDocumentOpeningLength)
        guard !opening.isEmpty, text.hasPrefix(opening) || recent.rawText.hasPrefix(text.prefix(Self.sameDocumentOpeningLength))
        else { return nil }
        recent.rawText = text
        recent.rawTypedLength = typedLength
        return recent
    }

    /// Commits the active field to `records` and makes it searchable. Called when focus moves to
    /// another field, recording stops, or the app is no longer eligible.
    private func finishActiveRecording() {
        guard let leaving = activeRecording else { return }
        let changed = materializeActiveRecording()
        if let finished = activeRecording {
            recentRecordings[finished.fieldKey] = finished
            if recentRecordings.count > Self.maximumRecentRecordings, let oldest = recentRecordings.values
                .min(by: { $0.createdAt < $1.createdAt }) {
                recentRecordings[oldest.fieldKey] = nil
            }
        }
        activeRecording = nil
        if changed {
            scheduleSave()
            // Usually a patch of the few records changed since the last full build; a full build,
            // when one is due, is debounced so a burst of field switches pays for one.
            refreshSearch(.debounced)
        } else if recordLeftOutOfSearch == leaving.recordID {
            // Left out of the latest build or patch only because it was being typed in.
            refreshSearch(.debounced)
        }
    }

    /// Copies the active field's scrubbed text into `records`. Returns whether anything changed.
    @discardableResult
    private func materializeActiveRecording() -> Bool {
        guard let active = activeRecording else { return false }
        let split = active.rawText.index(active.rawText.startIndex, offsetBy: min(active.rawTypedLength, active.rawText.count))
        let (text, typedLength) = TypingHistoryScrubber.scrub(
            before: String(active.rawText[..<split]), after: String(active.rawText[split...])
        )
        let existingIndex = records.firstIndex { $0.id == active.recordID }
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).count >= Self.minimumRecordedCharacters else {
            // The user cleared the field down to nothing worth keeping.
            if let existingIndex {
                records.remove(at: existingIndex)
                refreshCounts()
                markChanged(active.recordID)
                return true
            }
            return false
        }
        if let existingIndex {
            guard records[existingIndex].text != text || records[existingIndex].typedLength != typedLength else {
                return false
            }
            records[existingIndex].text = text
            records[existingIndex].typedLength = typedLength
            records[existingIndex].updatedAt = Date()
        } else {
            records.append(TypingHistoryRecord(
                id: active.recordID, bundleIdentifier: active.bundleIdentifier, domain: active.domain,
                createdAt: active.createdAt, updatedAt: Date(), text: text, source: .recorded,
                typedLength: typedLength
            ))
            trimToCapacity()
        }
        refreshCounts()
        markChanged(active.recordID)
        return true
    }

    private func trimToCapacity() {
        guard records.count > Self.maximumRecords else { return }
        records.sort { $0.updatedAt < $1.updatedAt }
        let excess = records.count - Self.maximumRecords
        for record in records.prefix(excess) {
            markChanged(record.id)
        }
        records.removeFirst(excess)
    }

    // MARK: - Import and deletion

    /// Imports a Cotypist `user_inputs.json` export. Entries whose text is already in history are
    /// skipped, so importing the same file twice adds nothing.
    func importCotypistExport(from url: URL) async {
        guard status == .ready, !isImporting else { return }
        isImporting = true
        defer { isImporting = false }
        let generation = persistenceGeneration
        do {
            let imported = try await Task.detached(priority: .userInitiated) {
                try CotypistExportImporter.records(fromExport: Data(contentsOf: url))
            }.value
            // Delete All ran while the file was being read; adding the import now would partly undo it.
            guard generation == persistenceGeneration else {
                lastImportMessage = "Import cancelled because typing history was deleted."
                return
            }
            let knownTexts = Set(records.map(\.text))
            let fresh = imported.filter { !knownTexts.contains($0.text) }
            records.append(contentsOf: fresh)
            trimToCapacity()
            refreshCounts()
            lastImportMessage = "Imported \(fresh.count) entries"
                + (imported.count > fresh.count ? " (\(imported.count - fresh.count) were already in your history)." : ".")
            scheduleSave()
            requestRebuild(.immediate)
        } catch {
            lastImportMessage = (error as? LocalizedError)?.errorDescription ?? "Import failed: \(error.localizedDescription)"
        }
    }

    /// Removes one app's records, keeping everything else. The field being typed in that app is
    /// dropped too, so it is not written back a few seconds later.
    func deleteRecords(forBundleIdentifier bundleIdentifier: String) {
        if activeRecording?.bundleIdentifier == bundleIdentifier { activeRecording = nil }
        recentRecordings = recentRecordings.filter { $0.value.bundleIdentifier != bundleIdentifier }
        let remaining = records.filter { $0.bundleIdentifier != bundleIdentifier }
        guard remaining.count != records.count else { return }
        for record in records where record.bundleIdentifier == bundleIdentifier {
            markChanged(record.id)
        }
        records = remaining
        refreshCounts()
        scheduleSave()
        // At once: the user asked for this app's writing to go, so it should stop appearing too.
        removeFromSearchNow()
    }

    private func refreshCounts() {
        recordCount = records.count
        recordCountsByApp = Dictionary(grouping: records, by: \.bundleIdentifier).mapValues(\.count)
    }

    /// Removes every record, the encrypted file, and its Keychain key.
    func deleteAll() {
        cancelScheduledSave()
        persistenceGeneration += 1
        activeRecording = nil
        recentRecordings = [:]
        records = []
        refreshCounts()
        base = nil
        changedSinceBase = []
        changedSinceRebuildStarted = nil
        recordLeftOutOfSearch = nil
        isPatchOwed = false
        publish(nil)
        // Discards a rebuild in flight and forgets waiting requests; there is nothing to rebuild.
        rebuildGeneration += 1
        rebuildSchedule.cancelPending()
        rebuildWakeTask?.cancel()
        rebuildWakeTask = nil
        lastImportMessage = nil
        do {
            // Waits for any save already writing, then deletes; saves captured earlier are dropped.
            try writer.destroy(generation: persistenceGeneration)
            status = .ready
        } catch {
            CotabbyLogger.app.error("Typing history could not be deleted: \(error)")
        }
    }

    // MARK: - SuggestionHistoryProviding

    func historyExamples(for context: FocusedInputContext, engine: SuggestionEngineKind) -> [String] {
        guard preferences.isUsingHistory, engine.isOnDevice, let index = search?.index else { return [] }
        let stableText = TypingHistoryQuery.stableText(from: context.precedingText)
        // The window title (an email subject, a document name) is the most stable topical signal a
        // field has, so it joins the query even before the first full block of words is typed.
        let queryText = [stableText, context.windowTitle ?? ""].joined(separator: " ")
        let cacheKey = "\(context.focusedInputIdentityKey)|\(queryText)"
        let ranked: [String]
        if let exampleCache, exampleCache.key == cacheKey {
            ranked = exampleCache.examples
        } else {
            ranked = index.examples(for: TypingHistoryQuery(
                text: queryText,
                bundleIdentifier: context.bundleIdentifier,
                domain: SurfaceContextComposer.registrableDomain(from: context.focusedURLString),
                currentFieldText: context.precedingText
            ), limit: Self.stickyExampleRankLimit)
            exampleCache = (cacheKey, ranked)
        }
        let fresh = Array(ranked.prefix(Self.shownExampleCount))
        // Keep the examples already in the prompt while the new ranking still lists them, and
        // replace a dropped one in its own slot. Each change of the examples re-decodes that prompt
        // section and everything after it (~100 ms on a 4B-class model), and a block boundary often
        // only reshuffles near-equal matches.
        let fieldKey = context.focusedInputIdentityKey
        var examples = fresh
        if let shown = shownExamples, shown.fieldKey == fieldKey, !shown.examples.isEmpty {
            examples = Self.stableExamples(shown: shown.examples, ranked: ranked, fresh: fresh)
        }
        shownExamples = (fieldKey, examples)
        return examples
    }

    /// How many examples a prompt shows, and how far down the ranking a shown one may fall and
    /// still be kept.
    private static let shownExampleCount = 2
    private static let stickyExampleRankLimit = 6

    /// Keeps every shown example that is still ranked, in its position, and fills only the slots of
    /// examples that dropped out with the best fresh ones. The prompt then diverges at the first
    /// replaced example instead of at the start of the section, so less of it is re-decoded.
    static func stableExamples(shown: [String], ranked: [String], fresh: [String]) -> [String] {
        var replacements = fresh.filter { !shown.contains($0) }
        var result: [String] = []
        for example in shown {
            if ranked.contains(example) {
                result.append(example)
            } else if !replacements.isEmpty {
                result.append(replacements.removeFirst())
            }
        }
        while result.count < fresh.count, !replacements.isEmpty {
            result.append(replacements.removeFirst())
        }
        return result
    }

    func phraseContinuation(for request: SuggestionRequest, engine: SuggestionEngineKind) -> String? {
        guard preferences.isUsingHistory, engine.isOnDevice, let phrases = search?.phrases else { return nil }
        // Text after the caret on the same line would be pushed along by an inserted phrase; leave
        // those mid-line positions to the model, which sees the trailing text.
        let restOfLine = request.context.trailingText.prefix { !$0.isNewline }
        guard restOfLine.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return phrases.continuation(
            after: request.context.precedingText,
            limits: TypingHistoryPhrasePredictor.Limits(
                maxWords: request.wordRange?.highWords ?? 8,
                allowsNewlines: request.isMultiLineEnabled
            )
        )
    }
}
