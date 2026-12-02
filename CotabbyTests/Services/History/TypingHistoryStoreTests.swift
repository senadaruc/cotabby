import CryptoKit
import XCTest
@testable import Cotabby

/// Keeps vault keys in memory so tests never touch the developer's login Keychain.
private final class InMemoryKeyStore: TypingHistoryKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: SymmetricKey?

    func existingKey() throws -> SymmetricKey? { lock.withLock { key } }
    func createKey() throws -> SymmetricKey {
        lock.withLock {
            let created = SymmetricKey(size: .bits256)
            key = created
            return created
        }
    }
    func deleteKey() throws { lock.withLock { key = nil } }
}

@MainActor
final class TypingHistoryStoreTests: XCTestCase {
    /// App-target MainActor classes crash the app-hosted runner when deallocated; keep them alive.
    private static var retained: [AnyObject] = []

    private var directory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("typing-history-\(UUID().uuidString)")
        suiteName = "cotabby.test.typingHistory.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeVault(keyStore: InMemoryKeyStore = InMemoryKeyStore()) -> TypingHistoryVault {
        TypingHistoryVault(fileURL: directory.appendingPathComponent("TypingHistory.sealed"), keyStore: keyStore)
    }

    private func makeStore(vault: TypingHistoryVault? = nil) -> TypingHistoryStore {
        let store = TypingHistoryStore(vault: vault ?? makeVault(), userDefaults: defaults, loadsArchive: false)
        Self.retained.append(store)
        return store
    }

    private func writeExport(_ rows: [[String: Any]]) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("user_inputs.json")
        try JSONSerialization.data(withJSONObject: rows).write(to: url)
        return url
    }

    private func signOffRows(count: Int) -> [[String: Any]] {
        (0..<count).map { index in
            ["appBundleIdentifier": "com.microsoft.Outlook",
             "textUpToCursor": "Topic \(index): the Imperum POC with Sentinel is going well.\nThanks!\nBest regards, Senad"]
        }
    }

    // MARK: - Vault

    func test_vaultRoundTripsAndTheFileHoldsNoPlaintext() throws {
        let vault = makeVault()
        let record = TypingHistoryRecord(
            id: UUID(), bundleIdentifier: "com.apple.mail", domain: nil, createdAt: Date(), updatedAt: Date(),
            text: "A very private sentence about the Imperum POC.", source: .recorded
        )

        try vault.save([record])

        XCTAssertEqual(try vault.load(), [record])
        let bytes = try Data(contentsOf: vault.fileURL)
        XCTAssertNil(bytes.range(of: Data("private sentence".utf8)))
    }

    func test_vaultWithoutItsKeyReportsCorruptionInsteadOfEmpty() throws {
        let keyStore = InMemoryKeyStore()
        let vault = makeVault(keyStore: keyStore)
        try vault.save([])
        try keyStore.deleteKey()

        XCTAssertThrowsError(try vault.load())
    }

    // MARK: - Preferences

    func test_preferencesDefaultOffAndPersist() {
        let store = makeStore()
        XCTAssertEqual(store.preferences, .defaults)

        store.setUsingHistory(true)
        store.setRecording(true)
        store.setExcluded("net.whatsapp.WhatsApp", excluded: true)

        let reloaded = makeStore()
        XCTAssertTrue(reloaded.preferences.isUsingHistory)
        XCTAssertTrue(reloaded.preferences.isRecording)
        XCTAssertEqual(reloaded.preferences.excludedBundleIdentifiers, ["net.whatsapp.WhatsApp"])
    }

    // MARK: - Import and use

    func test_importMakesHistoryUsableAndReimportAddsNothing() async throws {
        let store = makeStore()
        store.setUsingHistory(true)
        let url = try writeExport(signOffRows(count: 6))

        await store.importCotypistExport(from: url)
        XCTAssertEqual(store.recordCount, 6)
        await store.importCotypistExport(from: url)
        XCTAssertEqual(store.recordCount, 6)
        XCTAssertEqual(store.lastImportMessage, "Imported 0 entries (6 were already in your history).")

        let request = CotabbyTestFixtures.suggestionRequest(precedingText: "Thanks!\nBest regards, ")
        await waitUntil { store.phraseContinuation(for: request, engine: .appleIntelligence) != nil }
        XCTAssertEqual(store.phraseContinuation(for: request, engine: .appleIntelligence), "Senad")

        let context = CotabbyTestFixtures.focusedInputContext(
            bundleIdentifier: "com.microsoft.Outlook",
            precedingText: "Topic update: the Imperum POC with Sentinel is going well, the connectors look fine and stable today "
        )
        XCTAssertFalse(store.historyExamples(for: context, engine: .llamaOpenSource).isEmpty)
    }

    func test_historyIsNeverOfferedToTheEndpointOrWhenTurnedOff() async throws {
        let store = makeStore()
        store.setUsingHistory(true)
        await store.importCotypistExport(from: try writeExport(signOffRows(count: 6)))
        let request = CotabbyTestFixtures.suggestionRequest(precedingText: "Thanks!\nBest regards, ")
        await waitUntil { store.phraseContinuation(for: request, engine: .appleIntelligence) != nil }
        let context = CotabbyTestFixtures.focusedInputContext(
            bundleIdentifier: "com.microsoft.Outlook",
            precedingText: "Topic update: the Imperum POC with Sentinel is going well, the connectors look fine and stable today "
        )

        XCTAssertNil(store.phraseContinuation(for: request, engine: .openAICompatible))
        XCTAssertEqual(store.historyExamples(for: context, engine: .openAICompatible), [])
        // MLX runs on this Mac (127.0.0.1 server Cotabby owns), so history stays available to it.
        XCTAssertNotNil(store.phraseContinuation(for: request, engine: .mlx))

        store.setUsingHistory(false)
        XCTAssertNil(store.phraseContinuation(for: request, engine: .appleIntelligence))
        XCTAssertEqual(store.historyExamples(for: context, engine: .llamaOpenSource), [])
    }

    func test_importPersistsEncryptedAndReloads() async throws {
        let vault = makeVault()
        let store = makeStore(vault: vault)
        await store.importCotypistExport(from: try writeExport(signOffRows(count: 3)))
        store.flush()

        let reloaded = makeStore(vault: vault)
        await reloaded.loadArchive()
        XCTAssertEqual(reloaded.recordCount, 3)
    }

    func test_unrecognizedFileReportsAnErrorAndAddsNothing() async throws {
        let store = makeStore()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("other.json")
        try Data("{\"x\":1}".utf8).write(to: url)

        await store.importCotypistExport(from: url)

        XCTAssertEqual(store.recordCount, 0)
        XCTAssertEqual(store.lastImportMessage, CotypistExportImporter.ImportError.unrecognizedFormat.errorDescription)
    }

    // MARK: - Recording

    private func focus(_ text: String, element: String = "field", app: String = "com.apple.mail", isSecure: Bool = false) -> FocusSnapshot {
        let input = CotabbyTestFixtures.focusedInputSnapshot(
            bundleIdentifier: app, elementIdentifier: element, precedingText: text, isSecure: isSecure
        )
        return FocusSnapshot(applicationName: "Mail", bundleIdentifier: app, capability: .supported, context: input)
    }

    func test_recordingCapturesAFieldOnceFocusMovesOn() {
        let store = makeStore()
        store.setRecording(true)

        store.observe(focus("Hi Arnaud, the Imperum POC")) { true }
        store.observe(focus("Hi Arnaud, the Imperum POC is ready for review.")) { true }
        XCTAssertEqual(store.recordCount, 0, "The field being typed in is not committed yet")

        store.observe(focus("", element: "other")) { true }
        XCTAssertEqual(store.recordCount, 1)
    }

    /// Leaving a field asks for a debounced rebuild rather than an immediate one; after a burst of
    /// field switches the recorded writing still becomes searchable once the debounce passes.
    func test_aBurstOfRecordedFieldsBecomesSearchableAfterTheDebounce() async {
        let store = TypingHistoryStore(
            vault: makeVault(), userDefaults: defaults, loadsArchive: false, rebuildDebounce: .milliseconds(100)
        )
        Self.retained.append(store)
        store.setUsingHistory(true)
        store.setRecording(true)
        for field in 0..<6 {
            store.observe(focus(
                "Topic \(field): the pilot with Sentinel is going well.\nThanks!\nBest regards, Alex", element: "field-\(field)"
            )) { true }
        }
        store.observe(focus("", element: "elsewhere")) { true }
        XCTAssertEqual(store.recordCount, 6)

        let request = CotabbyTestFixtures.suggestionRequest(precedingText: "Thanks!\nBest regards, ")
        XCTAssertNil(store.phraseContinuation(for: request, engine: .appleIntelligence), "Not rebuilt before the debounce")
        await waitUntil { store.phraseContinuation(for: request, engine: .appleIntelligence) != nil }
        XCTAssertEqual(store.phraseContinuation(for: request, engine: .appleIntelligence), "Alex")
    }

    /// Once a full build exists, leaving a field patches it instead of rebuilding everything: the
    /// new writing becomes searchable even though the full-build debounce never ends in this test.
    func test_afterTheFirstBuildNewWritingIsPatchedInWithoutAFullRebuild() async throws {
        let store = TypingHistoryStore(
            vault: makeVault(), userDefaults: defaults, loadsArchive: false, rebuildDebounce: .seconds(600)
        )
        Self.retained.append(store)
        store.setUsingHistory(true)
        store.setRecording(true)
        await store.importCotypistExport(from: try writeExport(signOffRows(count: 6)))
        let signOff = CotabbyTestFixtures.suggestionRequest(precedingText: "Thanks!\nBest regards, ")
        await waitUntil { store.phraseContinuation(for: signOff, engine: .appleIntelligence) != nil }

        for field in 0..<4 {
            store.observe(focus("Note \(field). Ping me before the Lisbon offsite starts.", element: "note-\(field)")) { true }
        }
        store.observe(focus("", element: "elsewhere")) { true }

        let request = CotabbyTestFixtures.suggestionRequest(precedingText: "Sure. Ping me before the ")
        await waitUntil { store.phraseContinuation(for: request, engine: .appleIntelligence) != nil }
        XCTAssertEqual(store.phraseContinuation(for: request, engine: .appleIntelligence), "Lisbon offsite starts.")
        XCTAssertEqual(store.phraseContinuation(for: signOff, engine: .appleIntelligence), "Senad", "The full build still answers")
    }

    /// Deleting one app's records takes its writing out of search before the call returns, not
    /// after a background patch or rebuild.
    func test_deletingAnAppsRecordsRemovesThemFromSearchAtOnce() async throws {
        let store = TypingHistoryStore(
            vault: makeVault(), userDefaults: defaults, loadsArchive: false, rebuildDebounce: .seconds(600)
        )
        Self.retained.append(store)
        store.setUsingHistory(true)
        store.setRecording(true)
        await store.importCotypistExport(from: try writeExport(signOffRows(count: 6)))
        let signOff = CotabbyTestFixtures.suggestionRequest(precedingText: "Thanks!\nBest regards, ")
        await waitUntil { store.phraseContinuation(for: signOff, engine: .appleIntelligence) != nil }

        for field in 0..<4 {
            store.observe(focus("Note \(field). Ping me before the Lisbon offsite starts.", element: "note-\(field)")) { true }
        }
        store.observe(focus("", element: "elsewhere")) { true }
        let request = CotabbyTestFixtures.suggestionRequest(precedingText: "Sure. Ping me before the ")
        await waitUntil { store.phraseContinuation(for: request, engine: .appleIntelligence) != nil }

        store.deleteRecords(forBundleIdentifier: "com.apple.mail")
        XCTAssertNil(store.phraseContinuation(for: request, engine: .appleIntelligence))
        XCTAssertEqual(store.phraseContinuation(for: signOff, engine: .appleIntelligence), "Senad", "Other apps' writing stays")
    }

    func test_recordingSkipsSecureFieldsExcludedAppsAndDisallowedContexts() {
        let store = makeStore()
        store.setRecording(true)
        store.setExcluded("net.whatsapp.WhatsApp", excluded: true)

        store.observe(focus("correct horse battery staple password", isSecure: true)) { true }
        store.observe(focus("", element: "x")) { true }
        store.observe(focus("a long private chat message in WhatsApp", app: "net.whatsapp.WhatsApp")) { true }
        store.observe(focus("", element: "y")) { true }
        store.observe(focus("text typed while Cotabby is paused for now")) { false }
        store.observe(focus("", element: "z")) { true }

        XCTAssertEqual(store.recordCount, 0)
    }

    func test_recordingOffRecordsNothing() {
        let store = makeStore()

        store.observe(focus("Hi Arnaud, the Imperum POC is ready for review.")) { true }
        store.observe(focus("", element: "other")) { true }

        XCTAssertEqual(store.recordCount, 0)
    }

    func test_aFieldThatBlinksUnsupportedResumesTheSameRecord() {
        let store = makeStore()
        store.setRecording(true)
        let unsupported = FocusSnapshot(applicationName: "Mail", bundleIdentifier: "com.apple.mail", capability: .unsupported("blip"), context: nil)

        store.observe(focus("Hi Arnaud, the Imperum POC is ready")) { true }
        store.observe(unsupported) { true }
        store.observe(focus("Hi Arnaud, the Imperum POC is ready for review.")) { true }
        store.observe(focus("", element: "other")) { true }

        XCTAssertEqual(store.recordCount, 1)
    }

    func test_deleteAllRemovesRecordsAndTheFile() async throws {
        let vault = makeVault()
        let store = makeStore(vault: vault)
        await store.importCotypistExport(from: try writeExport(signOffRows(count: 3)))
        store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: vault.fileURL.path))

        store.deleteAll()

        XCTAssertEqual(store.recordCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.fileURL.path))
    }

    func test_countsByAppAndPerAppDeleteKeepOtherApps() async throws {
        let store = makeStore()
        var rows = signOffRows(count: 3)
        rows.append(["appBundleIdentifier": "net.whatsapp.WhatsApp", "textUpToCursor": "See you tomorrow at the office then!"])
        await store.importCotypistExport(from: try writeExport(rows))

        XCTAssertEqual(store.recordCountsByApp, ["com.microsoft.Outlook": 3, "net.whatsapp.WhatsApp": 1])

        store.deleteRecords(forBundleIdentifier: "com.microsoft.Outlook")

        XCTAssertEqual(store.recordCountsByApp, ["net.whatsapp.WhatsApp": 1])
        XCTAssertEqual(store.recordCount, 1)
    }

    // MARK: - Review fixes

    /// The background save runs a fixed delay after the first unsaved change; later keystrokes ride
    /// along instead of pushing it back, so steady typing cannot keep history unsaved indefinitely.
    func test_steadyTypingDoesNotPostponeTheBackgroundSave() async throws {
        let vault = makeVault()
        let store = TypingHistoryStore(
            vault: vault, userDefaults: defaults, loadsArchive: false, saveDelayNanoseconds: 200_000_000
        )
        Self.retained.append(store)
        store.setRecording(true)
        var text = "Hi Alex, the pilot with Sentinel is ready"
        store.observe(focus(text, element: "body")) { true }
        // A keystroke every 50 ms, never pausing anywhere near the save delay, until the archive
        // can be read back (bounded at 5 s). A save that every keystroke pushed back would never
        // land while this loop runs; how soon the detached write finishes is the runner's business.
        var savedRecords: [TypingHistoryRecord]?
        for _ in 0..<100 where savedRecords == nil {
            text += " and more"
            store.observe(focus(text, element: "body")) { true }
            try await Task.sleep(nanoseconds: 50_000_000)
            if FileManager.default.fileExists(atPath: vault.fileURL.path) {
                savedRecords = try? vault.load()
            }
        }

        XCTAssertEqual(savedRecords?.count, 1, "Saved while typing continued")
    }

    func test_aSaveCapturedBeforeDeleteAllIsNeverWritten() throws {
        let vault = makeVault()
        let writer = TypingHistoryWriter(vault: vault)
        let record = TypingHistoryRecord(
            id: UUID(), bundleIdentifier: "com.apple.mail", domain: nil, createdAt: Date(), updatedAt: Date(),
            text: "Deleted history must stay deleted.", source: .recorded
        )

        try writer.destroy(generation: 1)
        try writer.save([record], generation: 0, sequence: 1)

        XCTAssertFalse(FileManager.default.fileExists(atPath: vault.fileURL.path))
    }

    func test_anOlderSnapshotCannotOverwriteANewerOne() throws {
        let vault = makeVault()
        let writer = TypingHistoryWriter(vault: vault)
        func record(_ text: String) -> TypingHistoryRecord {
            TypingHistoryRecord(id: UUID(), bundleIdentifier: "a", domain: nil, createdAt: Date(), updatedAt: Date(),
                                text: text, source: .recorded)
        }

        try writer.save([record("newer snapshot text")], generation: 0, sequence: 2)
        try writer.save([record("older snapshot text")], generation: 0, sequence: 1)

        XCTAssertEqual(try vault.load().map(\.text), ["newer snapshot text"])
    }

    private func focus(_ text: String, element: String, sequence: UInt64, app: String = "com.apple.mail",
                       isIntegratedTerminal: Bool = false) -> FocusSnapshot {
        let input = CotabbyTestFixtures.focusedInputSnapshot(
            bundleIdentifier: app, elementIdentifier: element, precedingText: text,
            isIntegratedTerminal: isIntegratedTerminal, focusChangeSequence: sequence
        )
        return FocusSnapshot(applicationName: "Mail", bundleIdentifier: app, capability: .supported, context: input)
    }

    func test_returningToAFieldContinuesItsRecord() {
        let store = makeStore()
        store.setRecording(true)

        store.observe(focus("Hi Arnaud, the Imperum POC is ready", element: "body", sequence: 1)) { true }
        store.observe(focus("", element: "search", sequence: 2)) { true }
        store.observe(focus("Hi Arnaud, the Imperum POC is ready for review.", element: "body", sequence: 3)) { true }
        store.observe(focus("", element: "search", sequence: 4)) { true }

        XCTAssertEqual(store.recordCount, 1)
    }

    func test_aReusedElementWithDifferentTextStartsANewRecord() {
        let store = makeStore()
        store.setRecording(true)

        store.observe(focus("Hi Arnaud, the Imperum POC is ready for review.", element: "body", sequence: 1)) { true }
        store.observe(focus("", element: "other", sequence: 2)) { true }
        store.observe(focus("A completely different message about lunch plans today.", element: "body", sequence: 3)) { true }
        store.observe(focus("", element: "other", sequence: 4)) { true }

        XCTAssertEqual(store.recordCount, 2)
    }

    func test_terminalsAreNeverRecorded() {
        let store = makeStore()
        store.setRecording(true)

        store.observe(focus("export OPENAI_API_KEY and run the deploy script", element: "t", sequence: 1,
                            app: "com.googlecode.iterm2")) { true }
        store.observe(focus("git push origin main and then open the pull request", element: "vs", sequence: 2,
                            app: "com.microsoft.VSCode", isIntegratedTerminal: true)) { true }
        store.observe(focus("", element: "x", sequence: 3)) { true }

        XCTAssertEqual(store.recordCount, 0)
    }

    func test_unchangedTextDoesNotEvaluateTheSettingsGate() {
        let store = makeStore()
        store.setRecording(true)
        var gateCalls = 0

        store.observe(focus("Hi Arnaud, the Imperum POC is ready", element: "body", sequence: 1)) { gateCalls += 1; return true }
        store.observe(focus("Hi Arnaud, the Imperum POC is ready", element: "body", sequence: 1)) { gateCalls += 1; return true }

        XCTAssertEqual(gateCalls, 1)
    }

    /// Examples already in the prompt survive a new query block while the new ranking still lists
    /// them, so the prompt (and its KV cache) does not change on every block. A fresh store answers
    /// the same later query with a different top example, which proves the first store kept its
    /// examples on purpose rather than by coincidence.
    func test_shownExamplesStayWhileTheyRemainRanked() async throws {
        let rows: [[String: Any]] = [
            ["appBundleIdentifier": "com.example.TestApp", "textUpToCursor": "The Imperum connector plan review moved to Monday with the steering group."],
            ["appBundleIdentifier": "com.example.TestApp", "textUpToCursor": "Connector plan notes are ready for the Imperum steering group on Monday."],
            ["appBundleIdentifier": "com.example.TestApp", "textUpToCursor": "Detections rollout for the SOC analysts starts after the dashboard migration."]
        ]
        // Exactly 8 words, then exactly 16: each is one whole query block. The second block's new
        // words all belong to the third passage, so a fresh ranking puts it first.
        let opening = "Notes for Monday about the Imperum connector plan "
        let later = opening + "SOC analysts detections rollout after the dashboard migration "

        let sticky = makeStore()
        sticky.setUsingHistory(true)
        await sticky.importCotypistExport(from: try writeExport(rows))
        let first = CotabbyTestFixtures.focusedInputContext(precedingText: opening)
        await waitUntil { !sticky.historyExamples(for: first, engine: .llamaOpenSource).isEmpty }
        let shown = sticky.historyExamples(for: first, engine: .llamaOpenSource)
        XCTAssertFalse(shown.contains { $0.contains("Detections rollout") })

        let laterContext = CotabbyTestFixtures.focusedInputContext(precedingText: later)
        XCTAssertEqual(sticky.historyExamples(for: laterContext, engine: .llamaOpenSource), shown)

        let fresh = makeStore()
        fresh.setUsingHistory(true)
        await fresh.importCotypistExport(from: try writeExport(rows))
        await waitUntil { !fresh.historyExamples(for: laterContext, engine: .llamaOpenSource).isEmpty }
        XCTAssertNotEqual(fresh.historyExamples(for: laterContext, engine: .llamaOpenSource), shown,
                          "Without shown examples the later query must rank differently, or this test proves nothing")
    }

    /// A dropped example is replaced in its own slot; survivors keep their positions, so the prompt
    /// diverges as late as possible.
    func test_stableExamplesReplaceOnlyDroppedSlots() {
        XCTAssertEqual(TypingHistoryStore.stableExamples(shown: ["a", "b"], ranked: ["b", "a", "c"], fresh: ["b", "c"]), ["a", "b"])
        XCTAssertEqual(TypingHistoryStore.stableExamples(shown: ["a", "b"], ranked: ["b", "c"], fresh: ["c", "b"]), ["c", "b"])
        XCTAssertEqual(TypingHistoryStore.stableExamples(shown: ["a", "b"], ranked: ["a", "c"], fresh: ["c", "a"]), ["a", "c"])
        XCTAssertEqual(TypingHistoryStore.stableExamples(shown: ["a"], ranked: ["a", "c"], fresh: ["c", "a"]), ["a", "c"])
        XCTAssertEqual(TypingHistoryStore.stableExamples(shown: ["a", "b"], ranked: [], fresh: []), [])
    }
}
