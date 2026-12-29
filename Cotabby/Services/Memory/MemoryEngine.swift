import CryptoKit
import Foundation
import Logging

/// File overview:
/// Conversation memory, in-process: ingest, background indexing and search over the encrypted store.
///
/// Responsibilities:
/// - **Ingest**: the pipeline every message passes whichever reader produced it (exclusions,
///   retention, mail quote stripping, secret scrubbing), then the encrypted `MemoryStore`.
/// - **Indexing**: a background loop embeds stored messages with `EmbeddingCore` (llama.cpp) when
///   `EmbeddingSchedulePolicy` allows it, newest first, persisting each vector as it is computed so
///   an interrupted run resumes where it stopped, and keeps `FlatVectorIndex` in step. A second
///   task fills `KeywordIndex` from the stored messages once per launch, as nothing about their
///   words is kept on disk.
/// - **Search**: the scope rule suggestions rely on (this conversation, then conversations with
///   exactly the same people, never a guess on an ambiguous title; for a mail being written, only
///   stored mail with exactly its recipients), the wider search answers use
///   (any conversation of the sources the user marked for answers, plus the one being answered),
///   and the Playground's exploring search over every enabled source.
///
/// Lifetime and threading: built by `MemoryEngineController` when memory is switched on and dropped
/// when it is switched off. Every method is synchronous and thread-safe (the store, the index and
/// the configuration each have their own lock) and is called off the main actor; the indexing loop
/// is its own task. Nothing leaves the Mac, and nothing here talks to an endpoint model.
nonisolated final class MemoryEngine: @unchecked Sendable {
    struct Paths: Sendable {
        let dataDirectory: URL
        var store: URL { dataDirectory.appendingPathComponent("messages.sqlite") }
        /// The settings, sealed with the store's vault.
        var configuration: URL { dataDirectory.appendingPathComponent("config.sealed") }
        /// The plain settings file earlier builds wrote. Only the one-time migration in
        /// `loadConfiguration` reads it.
        var legacyConfiguration: URL { dataDirectory.appendingPathComponent("config.json") }
        /// Where "Start with default settings" keeps a settings file that could not be read.
        var unreadableConfiguration: URL { dataDirectory.appendingPathComponent("config.sealed.unreadable") }
        var unreadableLegacyConfiguration: URL { dataDirectory.appendingPathComponent("config.json.unreadable") }
    }

    /// How `loadConfiguration` came by the settings it returned, for the engine's log and status.
    enum ConfigurationLoad: Equatable, Sendable {
        /// Neither file exists.
        case fresh
        case sealed
        /// The plain file was sealed and removed just now.
        case migrated
        /// The plain file is in use but could not be sealed; it stays, and the next launch tries again.
        case migrationFailed
        /// A settings file is there but cannot be opened or read, and there is no plain one to go by:
        /// these are stand-in defaults.
        case unreadable
        /// The sealed file cannot be opened; the older plain file can, and stands in for it. Its
        /// sources are not searched (`enabledSources`).
        case unreadableUsingPlain

        /// Either way nothing is written, stored or purged until the user resolves it.
        var isUnreadable: Bool { self == .unreadable || self == .unreadableUsingPlain }
    }

    struct LoadedConfiguration {
        var configuration: MemoryConfiguration
        var outcome: ConfigurationLoad
        /// Set when a plain settings file is still on disk although the sealed one is in use.
        var leftover: MemoryPlainSettingsLeftover?
    }

    enum SettingsError: LocalizedError, Equatable {
        case unreadable

        var errorDescription: String? {
            "Memory's saved settings cannot be read, so they cannot be changed. " +
                "Settings → Memory offers to start with default settings."
        }
    }

    /// The scope of a suggestion's search.
    struct Scope: Hashable, Sendable {
        /// The chat name the focused window shows (never a mail subject: see `resolve`).
        var title: String?
        /// The sources serving the focused app; titles never match outside them.
        var sources: [String] = []
        /// An exact conversation (the Playground's picker).
        var conversation: (source: String, conversationID: String)?
        /// The recipients of the mail being written: only stored mail with exactly these people is
        /// searched, and `title` is ignored. Set by `MemoryRetriever` alone.
        var audience: [String]?
        /// Everything (the Playground's exploring mode; suggestions never use it).
        var global = false

        static func == (lhs: Scope, rhs: Scope) -> Bool {
            lhs.title == rhs.title && lhs.sources == rhs.sources && lhs.global == rhs.global
                && lhs.audience == rhs.audience
                && lhs.conversation?.source == rhs.conversation?.source
                && lhs.conversation?.conversationID == rhs.conversation?.conversationID
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(title)
            hasher.combine(sources)
            hasher.combine(global)
            hasher.combine(audience)
            hasher.combine(conversation?.source)
            hasher.combine(conversation?.conversationID)
        }
    }

    let paths: Paths
    let modelIdentifier: String
    private let modelPath: String
    private let store: MemoryStore
    private let embedding: any PassageEmbedding
    private let index = FlatVectorIndex(dimensions: 0)
    /// The words of every stored message. Unlike `index` it depends on neither the model nor how
    /// passages are cut, so it stays when those change. Internal for the tests of its build.
    let keywords = KeywordIndex()
    private let conditions: @Sendable () async -> EmbeddingSchedulePolicy.Conditions
    /// The clock retention goes by (a test moves it instead of waiting).
    private let now: @Sendable () -> Date

    private let configurationLock = NSLock()
    private var configurationValue: MemoryConfiguration
    /// Under `configurationLock`, written only with `writeLock` held too.
    private var settingsUnreadableValue: Bool

    private let statusLock = NSLock()
    private var statusValue = MemoryEngineStatus()
    private var statusCallback: (@Sendable (MemoryEngineStatus) -> Void)?
    /// Called with every status change, on an arbitrary thread. Kept under `statusLock`: the
    /// indexing loop already reports while the controller sets this on the main actor, and an
    /// unsynchronized closure (two words) could be read half written.
    var onStatusChange: (@Sendable (MemoryEngineStatus) -> Void)? {
        get {
            statusLock.lock()
            defer { statusLock.unlock() }
            return statusCallback
        }
        set {
            statusLock.lock()
            statusCallback = newValue
            statusLock.unlock()
        }
    }

    /// Serializes everything that writes messages (`ingest`) with everything that removes them or
    /// changes what may be stored (settings, forget, delete). Without it an ingest that filtered
    /// with the old settings could write an excluded conversation back after its purge.
    private let writeLock = NSLock()
    private let generationLock = NSLock()
    private var dataGenerationValue: UInt64 = 0

    private var indexingTask: Task<Void, Never>?
    private var keywordTask: Task<Void, Never>?
    /// Set once the engine is being stopped: a sync still holding it must not write any more.
    private let stoppedLock = NSLock()
    private var stopped = false
    private let wakeLock = NSLock()
    private var wakeRequested = false

    /// Mail sources: searched as a conversation only by exact id or exact audience, never by title.
    static let mailSources: Set<String> = ["apple_mail", "outlook"]

    /// Messages read per indexing step, and passages embedded per native call (small, so a query
    /// waiting for the model waits for at most one call).
    static let messagesPerStep = 32
    static let passagesPerCall = 8
    /// Embedded after a message fails by itself, to tell a bad message from a failing model: a text
    /// any working model manages.
    static let probeText = "Hello, how are you?"
    /// Messages read per page while the keyword index is built: `writeLock` is held for one page,
    /// some tens of milliseconds.
    static let messagesPerKeywordPage = 500
    /// How often a running engine removes what has passed the retention limit since it started.
    static let retentionPurgeInterval: TimeInterval = 6 * 3600

    /// Opens the store with the root key and loads the settings. Throws `MemoryVault.VaultError
    /// .keyMismatch` when the store was encrypted with another key.
    init(
        paths: Paths, rootKey: SymmetricKey, modelURL: URL,
        conditions: @escaping @Sendable () async -> EmbeddingSchedulePolicy.Conditions,
        embedding: any PassageEmbedding = EmbeddingCore(), now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.paths = paths
        self.embedding = embedding
        self.now = now
        self.conditions = conditions
        modelPath = modelURL.path
        let size = (try? FileManager.default.attributesOfItem(atPath: modelURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        modelIdentifier = "\(modelURL.deletingPathExtension().lastPathComponent)@\(size)"
        try FileManager.default.createDirectory(at: paths.dataDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        store = try MemoryStore(path: paths.store, vault: MemoryVault(rootKey: rootKey))
        // After the store, which refuses a wrong key when it already exists. A store made just now
        // accepts whatever key the Keychain gave, so older sealed settings may not open with it.
        let loaded = Self.loadConfiguration(paths, vault: store.vault)
        configurationValue = loaded.configuration
        settingsUnreadableValue = loaded.outcome.isUnreadable
        statusValue.settingsUnreadable = loaded.outcome.isUnreadable
        statusValue.plainSettingsInUse = loaded.outcome == .unreadableUsingPlain
        statusValue.plainSettingsLeftover = loaded.leftover
        statusValue.modelBytes = size
        statusValue.modelName = modelURL.deletingPathExtension().lastPathComponent
        // Set before the engine is shared: the store calls it before it removes or replaces rows.
        store.willRemove = { [weak self] in self?.bumpDataGeneration() }
        store.didSetAsideUnreadable = { [weak self] count in
            self?.log("set aside \(count) stored messages that could not be decrypted")
        }
        logConfigurationLoad(loaded)
        let migration = store.openingMigration
        if !migration.rereadSources.isEmpty {
            log("record ids are keyed now: \(migration.legacyRecords) stored messages keep their rows and are renamed "
                + "as they are read again; reading \(migration.rereadSources.joined(separator: ", ")) again once")
        }
        switch store.keywordTableRemoval {
        case .nothingToDo: break
        case .reclaimedSpace:
            log("removed the keyword tables earlier builds kept on disk; the store is \(databaseBytes() / 1_000_000) MB now")
        case .spaceNotReclaimed(let reason):
            log("removed the keyword tables earlier builds kept on disk, but could not shrink the store yet: \(reason)")
        case .tagsRemain(let reason, let scrubFailure):
            statusValue.holdsOldWordTags = true
            CotabbyLogger.app.error(
                """
                Memory: the word tags earlier builds kept are still in the store's file. It could not be shrunk \
                (\(reason)) nor its free pages overwritten (\(scrubFailure)); the next launch tries again
                """, metadata: ["category": .string("memory")])
        }
    }

    deinit {
        indexingTask?.cancel()
        keywordTask?.cancel()
    }

    /// Changes whenever stored messages are removed, replaced or moved, or the settings change
    /// (forget, delete, never-remember, retention, a source switched off, a deleted document). It
    /// moves twice: once before anything is removed (the store calls back, still holding the
    /// rows) and once after. A search result is only good while it has not moved since the search
    /// started; callers that keep results (`MemoryRetriever`) check and store them inside
    /// `withDataGeneration`, so nothing deleted is kept or served from a cache.
    var dataGeneration: UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return dataGenerationValue
    }

    /// Runs `body` with the current data generation while no removal can begin (the generation
    /// cannot move until `body` returns). Keep `body` short: removals wait for it.
    func withDataGeneration<T>(_ body: (UInt64) throws -> T) rethrows -> T {
        generationLock.lock()
        defer { generationLock.unlock() }
        return try body(dataGenerationValue)
    }

    /// This engine's identity: a cache filled under one engine is never served under the next,
    /// even one created at the same address after memory was switched off and on.
    let instanceID = UUID()

    private func bumpDataGeneration() {
        generationLock.lock()
        dataGenerationValue &+= 1
        generationLock.unlock()
    }

    // MARK: - Lifecycle

    /// Loads the embedding model and the vector index, applies retention, and starts background
    /// indexing and the keyword index's build.
    func start() throws {
        try embedding.load(modelPath: modelPath)
        if try store.invalidateVectors(notMadeBy: modelIdentifier) > 0 {
            log("embedding model changed; messages will be indexed again")
        }
        // One more attempt per launch: a failure that was not the message's own heals, and one that
        // was costs a single failed call.
        let retried = try store.retrySetAside()
        if retried > 0 { log("trying \(retried) messages again that could not be indexed before") }
        try writeLock.withLock {
            try purgeForPrivacy()
            try loadIndex()
        }
        indexingTask?.cancel()
        indexingTask = Task.detached(priority: .utility) { [weak self] in
            await self?.indexingLoop()
        }
        keywordTask?.cancel()
        keywordTask = Task.detached(priority: .utility) { [weak self] in
            await self?.buildKeywordIndex()
        }
    }

    func stop() {
        markStopped()
        indexingTask?.cancel()
        indexingTask = nil
        keywordTask?.cancel()
        keywordTask = nil
        embedding.unload()
    }

    /// Stops, and returns once nothing here touches the store any more: the background tasks have
    /// ended, and so has whatever was writing. The controller waits for this before it opens the
    /// store again, since the next engine may rewrite the whole file.
    func stopAndWait() async {
        let tasks = [indexingTask, keywordTask]
        stop()
        for task in tasks { await task?.value }
        // A sync's page that was being stored when `markStopped` was called; the next one stores nothing.
        writeLock.withLock {}
    }

    /// Makes every later `ingest` a no-op. Cheap and synchronous, so the controller calls it the
    /// moment memory is switched off, before the slower `stop` runs off the main actor.
    func markStopped() {
        stoppedLock.lock()
        stopped = true
        stoppedLock.unlock()
    }

    var isStopped: Bool {
        stoppedLock.lock()
        defer { stoppedLock.unlock() }
        return stopped
    }

    /// Fills the empty index from the store, a page at a time, so loading never needs a second copy
    /// of it. Only at start: from then on every change to the store edits the index in place. Throws
    /// rather than leave messages the store marks indexed out of every search by meaning.
    ///
    /// The caller holds `writeLock` for the whole load: between two pages the store's lock is free,
    /// and a removal there could take a message whose vector is already on its way into the index.
    private func loadIndex() throws {
        index.removeAll()
        do {
            index.reserveCapacity(try store.vectorCount())
            var unreadable = 0
            var next: Int64? = 0
            while let rowID = next {
                let page = try store.vectorPage(model: modelIdentifier, after: rowID)
                index.upsert(page.vectors)
                unreadable += page.unreadable
                next = page.nextRowID
            }
            if unreadable > 0 { log("\(unreadable) stored vectors could not be decrypted and are not searched") }
        } catch {
            index.removeAll()
            CotabbyLogger.app.error("Memory: loading the index failed: \(error.localizedDescription)",
                                    metadata: ["category": .string("memory")])
            throw error
        }
        refreshIndexStatus()
    }

    /// Fills the keyword index from the stored messages, then marks it ready; until then scoped
    /// searches decrypt and rank instead, and wider ones have no keyword side. Its own task, not a
    /// part of `start`, because splitting every message into words takes seconds.
    private func buildKeywordIndex() async {
        guard !keywords.isReady else { return }
        let started = Date()
        var next: Int64? = 0
        var hasFailed = false
        while let rowID = next, !Task.isCancelled {
            do {
                next = try addKeywordPage(after: rowID)
                // A real pause, not only a yield: the lock goes to whoever asks first, and a loop that
                // takes it straight back can keep a waiting sync out for the whole build.
                try? await Task.sleep(nanoseconds: 1_000_000)
            } catch {
                if !hasFailed { log("building the keyword index failed, trying again: \(error.localizedDescription)") }
                hasFailed = true
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
        guard next == nil else { return }  // Stopped.
        let documents = keywords.documentCount
        let bytes = keywords.byteSize
        updateStatus { status in
            status.keywordIndexReady = true
            status.keywordBytes = bytes
        }
        wakeIndexing()  // So the activity line stops saying it is being prepared.
        log("keyword index ready: \(documents) messages, \(bytes / 1_000_000) MB, in "
            + String(format: "%.1f s", Date().timeIntervalSince(started)))
    }

    /// Adds one page of stored messages to the keyword index; after the last one, marks it ready.
    /// Returns where the next page starts, nil after the last. Internal so tests can stop between pages.
    ///
    /// Holds `writeLock` from reading the page until it is in the index. Everything that stores or
    /// removes messages changes the store and this index under the same lock, so a message on the
    /// page cannot be deleted or edited in between, and then come back from the page's older copy.
    /// A change between two pages needs nothing more: what was removed is not read any more, and
    /// what was stored or edited is in the index already, up to date, and is left alone here.
    func addKeywordPage(after rowID: Int64, limit: Int = messagesPerKeywordPage) throws -> Int64? {
        writeLock.lock()
        defer { writeLock.unlock() }
        // Splitting text into words makes many temporary Foundation objects; they go with each page.
        return try autoreleasepool {
            let page = try store.keywordPage(after: rowID, limit: limit)
            for message in page.messages where !keywords.contains(recordID: message.recordID) {
                keywords.upsert(recordID: message.recordID, source: message.source,
                                conversationKey: message.conversationKey, text: message.text)
            }
            if page.nextRowID == nil { keywords.markReady() }
            return page.nextRowID
        }
    }

    /// Reports what the indexes and the store hold now. Read before `updateStatus`, which must not
    /// wait for an index's lock (a search can hold it for a while) with the status lock taken.
    private func refreshIndexStatus() {
        let passages = index.count
        let vectorBytes = index.byteSize
        let dimensions = index.dimensions
        let keywordBytes = keywords.byteSize
        let databaseBytes = databaseBytes()
        let holdsOldWordTags = store.holdsOldWordTags
        updateStatus { status in
            status.holdsOldWordTags = holdsOldWordTags
            status.passages = passages
            status.vectorBytes = vectorBytes
            status.dimensions = dimensions
            status.keywordBytes = keywordBytes
            status.databaseBytes = databaseBytes
        }
    }

    /// The store's size on disk: the database and its write-ahead log (recent writes not yet folded
    /// into the database live there, sometimes tens of megabytes).
    private func databaseBytes() -> Int64 {
        [paths.store.path, paths.store.path + "-wal"].reduce(Int64(0)) { total, path in
            total + ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    // MARK: - Configuration

    var configuration: MemoryConfiguration {
        configurationLock.lock()
        defer { configurationLock.unlock() }
        return configurationValue
    }

    /// Whether the saved settings cannot be read (`ConfigurationLoad.isUnreadable`).
    var settingsUnreadable: Bool {
        configurationLock.lock()
        defer { configurationLock.unlock() }
        return settingsUnreadableValue
    }

    /// Applies a change to the settings and saves them, then does what the change requires: purge
    /// what privacy now excludes, or re-index when passages are cut differently. Refused while the
    /// saved settings are unreadable: saving would replace never-remember lists nobody has seen.
    ///
    /// Saved before they are applied. When the save fails (a full disk), nothing has changed, here
    /// or on disk: a never-remember entry never looks applied while its messages are still there,
    /// and trying again is still a change, so it still purges.
    func updateConfiguration(_ change: (inout MemoryConfiguration) -> Void) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !settingsUnreadable else { throw SettingsError.unreadable }
        // `writeLock` is held, and nothing writes the settings without it: they cannot change
        // between this read and the assignment below.
        let before = configuration
        var after = before
        change(&after)
        try Self.saveConfiguration(after, to: paths.configuration, vault: store.vault)
        configurationLock.withLock { configurationValue = after }
        // Results found under the old settings (a source now off, a conversation now excluded)
        // are stale from here on, and again once the purge below is done.
        bumpDataGeneration()
        defer { bumpDataGeneration() }
        if after.privacy != before.privacy {
            try purgeForPrivacy()
        }
        // A source reading another folder now: what it read from the old one (records, cursor)
        // must not stay, or the new folder's older files would be skipped and same-named ones
        // take over the old records.
        for (id, settings) in after.sources {
            let old = before.sources[id]?.options[Self.folderOption] ?? ""
            if !old.isEmpty, (settings.options[Self.folderOption] ?? "") != old {
                try store.deleteSource(id)
                index.remove(source: id)
                keywords.remove(source: id)
                refreshIndexStatus()
            }
        }
        if after.index.chunkSize != before.index.chunkSize || after.index.chunkOverlap != before.index.chunkOverlap {
            try store.resetIndex()
            index.removeAll()  // Only the vectors: words do not depend on passages.
            refreshIndexStatus()
        }
        wakeIndexing()
    }

    /// The option naming a source's folder (the Documents Folder source).
    static let folderOption = "folder"

    /// "Start with default settings", the one way out of unreadable settings, taken only when the
    /// user confirms it. It never deletes a message and never starts reading: every source comes out
    /// switched off and retention "keep forever", and no purge runs here (the never-remember lists it
    /// keeps are applied to what is stored at the next start, or when they next change). The older plain file, when
    /// it can be read, gives the never-remember lists and the tuning values; it may be out of date, so
    /// its retention limit and enabled sources are not trusted. The unreadable file is kept under
    /// another name.
    func replaceUnreadableSettings() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard settingsUnreadable else { return }
        let files = FileManager.default
        let sealed = paths.configuration
        let plain = paths.legacyConfiguration
        let carried = Self.plainConfiguration(plain)
        var replacement = carried ?? MemoryConfiguration()
        replacement.privacy.retentionDays = 0
        replacement.sources = replacement.sources.mapValues { settings in
            var off = settings
            off.enabled = false
            return off
        }
        let hadSealed = files.fileExists(atPath: sealed.path)
        if hadSealed {
            // Linked, not moved: with no `config.sealed` at all, a crash here would make the next
            // launch a fresh start, with the default retention limit. Replacing an earlier copy is
            // safe because `saveConfiguration` never puts a file that does not read back into
            // `config.sealed`: what is there now is not a failed attempt of this reset.
            let aside = paths.unreadableConfiguration
            try? files.removeItem(at: aside)
            try files.linkItem(at: sealed, to: aside)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: aside.path)
        }
        try Self.saveConfiguration(replacement, to: sealed, vault: store.vault)
        var leftover: MemoryPlainSettingsLeftover?
        if carried != nil {
            leftover = Self.removePlainSettings(plain)
        } else if files.fileExists(atPath: plain.path) {
            // The damaged plain file was the unreadable one only if there was no sealed file.
            try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plain.path)
            if hadSealed || rename(plain.path, paths.unreadableLegacyConfiguration.path) != 0 {
                leftover = .unreadable
            }
        }
        bumpDataGeneration()
        defer { bumpDataGeneration() }
        configurationLock.lock()
        configurationValue = replacement
        settingsUnreadableValue = false
        configurationLock.unlock()
        updateStatus { status in
            status.settingsUnreadable = false
            status.plainSettingsInUse = false
            status.plainSettingsLeftover = leftover
        }
        log("replaced the unreadable settings file at the user's request")
        wakeIndexing()
    }

    /// The one way the settings are read. A sealed file wins; without one, a plain file from an
    /// earlier build is migrated (sealed, read back, compared, and only then removed, so a crash at
    /// any point leaves at least one good copy). Never writes over a file it could not read.
    static func loadConfiguration(_ paths: Paths, vault: MemoryVault) -> LoadedConfiguration {
        let sealed = paths.configuration
        let plain = paths.legacyConfiguration
        let hasPlain = FileManager.default.fileExists(atPath: plain.path)
        if FileManager.default.fileExists(atPath: sealed.path) {
            guard let configuration = sealedConfiguration(sealed, vault: vault) else {
                // The plain file stays: it is then the only copy of the lists anyone can read.
                if let older = plainConfiguration(plain) {
                    return LoadedConfiguration(configuration: older, outcome: .unreadableUsingPlain)
                }
                return LoadedConfiguration(configuration: standInConfiguration, outcome: .unreadable)
            }
            // Left over from a migration cut short before its last step. A plain file that does not
            // decode was never carried over, so it is not ours to remove.
            var leftover: MemoryPlainSettingsLeftover?
            if hasPlain { leftover = plainConfiguration(plain) == nil ? .unreadable : removePlainSettings(plain) }
            return LoadedConfiguration(configuration: configuration, outcome: .sealed, leftover: leftover)
        }
        guard hasPlain else { return LoadedConfiguration(configuration: MemoryConfiguration(), outcome: .fresh) }
        guard let configuration = plainConfiguration(plain) else {
            return LoadedConfiguration(configuration: standInConfiguration, outcome: .unreadable)
        }
        do {
            try saveConfiguration(configuration, to: sealed, vault: vault)
            guard sealedConfiguration(sealed, vault: vault) == configuration else {
                throw MemoryVault.VaultError.malformed
            }
        } catch {
            // A sealed file that does not read back would win over the good plain one next time.
            if sealedConfiguration(sealed, vault: vault) != configuration {
                try? FileManager.default.removeItem(at: sealed)
            }
            return LoadedConfiguration(configuration: configuration, outcome: .migrationFailed)
        }
        return LoadedConfiguration(configuration: configuration, outcome: .migrated, leftover: removePlainSettings(plain))
    }

    /// The one way the settings are written: JSON, sealed, replaced atomically. The temporary file is
    /// private from its creation, and on the disk and read back before it takes the old one's place,
    /// so the settings file is only ever replaced by one that opens.
    static func saveConfiguration(_ configuration: MemoryConfiguration, to url: URL, vault: MemoryVault) throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(configuration)
        let blob = try vault.sealData(json)
        let temporary = url.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: temporary)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: blob)
            try handle.synchronize()
            try handle.close()
            guard try vault.openData(Data(contentsOf: temporary)) == json else { throw MemoryVault.VaultError.malformed }
            guard rename(temporary.path, url.path) == 0 else { throw posixError() }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func removePlainSettings(_ url: URL) -> MemoryPlainSettingsLeftover? {
        do {
            try FileManager.default.removeItem(at: url)
            return nil
        } catch {
            return .notRemoved
        }
    }

    /// Defaults that remove nothing. They stand in for settings that exist but cannot be read, and
    /// the user may have asked to keep everything: the default retention limit would delete messages.
    private static var standInConfiguration: MemoryConfiguration {
        var configuration = MemoryConfiguration()
        configuration.privacy.retentionDays = 0
        return configuration
    }

    private static func sealedConfiguration(_ url: URL, vault: MemoryVault) -> MemoryConfiguration? {
        guard let blob = try? Data(contentsOf: url), let data = try? vault.openData(blob) else { return nil }
        return decodeConfiguration(data)
    }

    private static func plainConfiguration(_ url: URL) -> MemoryConfiguration? {
        (try? Data(contentsOf: url)).flatMap(decodeConfiguration)
    }

    private static func decodeConfiguration(_ data: Data) -> MemoryConfiguration? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(MemoryConfiguration.self, from: data)
    }

    /// Says which case happened, never what the settings hold (they name people and conversations).
    private func logConfigurationLoad(_ loaded: LoadedConfiguration) {
        let metadata: Logger.Metadata = ["category": .string("memory")]
        switch loaded.outcome {
        case .fresh, .sealed: break
        case .migrated: log("sealed the settings file earlier builds kept as plain text")
        case .migrationFailed:
            log("could not seal the plain settings file; using it as it is and trying again at the next launch")
        case .unreadable:
            CotabbyLogger.app.error("Memory: the saved settings cannot be read; the file is kept", metadata: metadata)
        case .unreadableUsingPlain:
            CotabbyLogger.app.error(
                "Memory: the sealed settings cannot be read; the older plain file is in use and kept", metadata: metadata)
        }
        switch loaded.leftover {
        case nil: break
        case .unreadable:
            CotabbyLogger.app.warning("Memory: an older plain settings file cannot be read and is left in place",
                                      metadata: metadata)
        case .notRemoved:
            CotabbyLogger.app.warning("Memory: the plain settings file is sealed but could not be removed",
                                      metadata: metadata)
        }
    }

    /// The sources that may be searched and indexed. None while the settings are unreadable, even
    /// when an older plain file stands in for them: it may have a source on that was switched off since.
    private var enabledSources: [String] {
        let settings = configurationLock.withLock { settingsUnreadableValue ? nil : configurationValue }
        return (settings?.enabledSourceIDs ?? []).filter { MemorySourceCatalog.descriptor($0) != nil }
    }

    // MARK: - Sources

    func sources() -> [MemorySource] {
        let configuration = configuration
        return MemorySourceCatalog.all.map { descriptor in
            let settings = configuration.sources[descriptor.id]
            let stats = (try? store.sourceStats(descriptor.id)).map {
                MemorySource.Stats(messages: $0.messages, pending: $0.pending, conversations: $0.conversations,
                                   newestTimestamp: $0.newestTimestamp, lastSync: $0.lastSync,
                                   lastChecked: $0.lastChecked)
            } ?? .empty
            return MemorySource(
                id: descriptor.id, title: descriptor.title, description: descriptor.description,
                appBundleIds: descriptor.appBundleIds, requirements: descriptor.requirements,
                optionsSchema: descriptor.optionsSchema, enabled: settings?.enabled ?? false,
                options: settings?.options ?? [:],
                isAnswerSource: MemorySourceCatalog.isAnswerSource(descriptor.id, settings: settings), stats: stats
            )
        }
    }

    func cursor(source: String) -> String? {
        try? store.cursor(source: source)
    }

    /// Records that `source` was just read through without error. A no-op once memory is stopped or
    /// the source is off, like `ingest`: under `writeLock`, so it cannot write back a row for a
    /// source that was switched off or deleted while the sync was ending.
    func markChecked(source: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !isStopped, !settingsUnreadable, configuration.sources[source]?.enabled == true else { return }
        try store.setChecked(source: source, at: now())
    }

    /// Deletes everything stored from one source.
    func forget(source: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try store.deleteSource(source)
        index.remove(source: source)
        keywords.remove(source: source)
        refreshIndexStatus()
        bumpDataGeneration()
    }

    /// Embeds every stored message again. Under `writeLock`: an indexing step saved between the two
    /// resets would keep its vectors in the store and lose them from the index until the next launch.
    func rebuildIndex() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try store.resetIndex()
        index.removeAll()
        refreshIndexStatus()
        wakeIndexing()
    }

    /// Forgets every message, vector and cursor. Settings stay. Throws when the store's file could
    /// not be shrunk, although everything is deleted by then.
    func deleteEverything() throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try store.deleteEverything()
        index.removeAll()
        keywords.removeAll()
        bumpDataGeneration()
        // Last, since it can fail (it needs free disk): the messages are gone from the store either
        // way, and must be gone from memory and from every cache too.
        defer { refreshIndexStatus() }
        try store.reclaimSpace()
    }

    // MARK: - Ingest

    struct IngestResult: Equatable, Sendable {
        let stored: Int
        let dropped: Int
    }

    /// The pipeline every message passes: exclusions, retention, mail quote stripping, secret
    /// scrubbing, then the encrypted store. `cursor` is saved after the records, so an interrupted
    /// sync resumes after the last batch stored.
    @discardableResult
    func ingest(
        source: String, records: [MemoryIngestRecord], cursor: String?, completeConversations: Set<String> = []
    ) throws -> IngestResult {
        // Held for the whole page: the settings it filters with stay the settings in force until
        // its records are written (see `writeLock`).
        writeLock.lock()
        defer { writeLock.unlock() }
        let configuration = configuration
        guard !isStopped, !settingsUnreadable, configuration.sources[source]?.enabled == true else {
            return IngestResult(stored: 0, dropped: records.count)
        }
        let excludedConversations = Set(configuration.privacy.excludedConversations)
        let excludedPeople = Set(configuration.privacy.excludedParticipants.map(ParticipantNormalizer.normalize))
        let cutoff = retentionCutoff(configuration)
        var kept: [MemoryIngestRecord] = []
        var dropped = 0
        for record in records {
            let people = Set((record.participants + [record.sender]).map(ParticipantNormalizer.normalize))
            if Self.isExcluded(conversationID: record.conversationID, by: excludedConversations)
                || !excludedPeople.isDisjoint(with: people)
                || (!MemorySourceCatalog.keepsAllDates(source) && (cutoff.map { record.timestamp < $0 } ?? false)) {
                dropped += 1
                continue
            }
            let text = record.subject != nil ? MailQuoteStripper.strip(record.text) : record.text
            guard let cleaned = MemoryTextScrubber.scrub(text) else {
                dropped += 1
                continue
            }
            kept.append(MemoryIngestRecord(
                sourceMessageID: record.sourceMessageID, conversationID: record.conversationID,
                conversationTitle: record.conversationTitle, sender: record.sender, isFromMe: record.isFromMe,
                timestamp: record.timestamp, text: cleaned, participants: record.participants, subject: record.subject
            ))
        }
        var stored = 0
        var adoptedLegacyRecords = 0
        // Short transactions, so a search never waits behind a whole sync.
        for start in stride(from: 0, to: kept.count, by: 200) {
            let batch = Array(kept[start..<min(start + 200, kept.count)])
            let result = try store.upsert(source: source, records: batch)
            stored += result.changed
            index.remove(recordIDs: Set(result.replacedRecordIDs + result.legacyRecordIDs))
            indexKeywords(source: source, batch: batch, result: result)
            // Rows renamed from a legacy record id keep their vectors: the index takes them under
            // the new id (a renamed message that also changed has none left, and is indexed again).
            if !result.adoptedRecordIDs.isEmpty {
                index.upsert((try? store.vectors(model: modelIdentifier, recordIDs: result.adoptedRecordIDs)) ?? [])
                adoptedLegacyRecords += result.adoptedRecordIDs.count
            }
            // Replaced or moved messages: lines found before are stale (the store moved the
            // generation before writing, this is the second move).
            if !result.replacedRecordIDs.isEmpty || !result.legacyRecordIDs.isEmpty { bumpDataGeneration() }
        }
        if let cursor { try store.setCursor(cursor, source: source) }
        if !completeConversations.isEmpty {
            // Read whole: what memory held for them beyond this page's records is gone from the source.
            let kept = Set(kept.map { store.recordID(source: source, sourceMessageID: $0.sourceMessageID) })
            let removed = try store.removeRecords(source: source, inConversations: completeConversations, notIn: kept)
            if !removed.isEmpty {
                index.remove(recordIDs: Set(removed))
                keywords.remove(recordIDs: Set(removed))
                bumpDataGeneration()
            }
        }
        if adoptedLegacyRecords > 0 { log("\(source): \(adoptedLegacyRecords) messages moved to keyed record ids") }
        let keywordBytes = keywords.byteSize
        let databaseBytes = databaseBytes()
        updateStatus { status in
            status.keywordBytes = keywordBytes
            status.databaseBytes = databaseBytes
        }
        if stored > 0 { wakeIndexing() }
        return IngestResult(stored: stored, dropped: dropped)
    }

    /// Brings the keyword index in step with an upsert, so a message is findable by its words as
    /// soon as it is stored; its vectors follow when indexing reaches it. The caller holds `writeLock`.
    private func indexKeywords(source: String, batch: [MemoryIngestRecord], result: MemoryStore.UpsertResult) {
        keywords.remove(recordIDs: Set(result.legacyRecordIDs))
        // A renamed row has to be added under its new id even when its text did not change.
        let recordIDs = Set(result.changedRecordIDs + result.adoptedRecordIDs)
        guard !recordIDs.isEmpty else { return }
        // A batch may hold a message twice; the store keeps the later one, and so does this.
        var records: [String: MemoryIngestRecord] = [:]
        for record in batch { records[store.recordID(source: source, sourceMessageID: record.sourceMessageID)] = record }
        for recordID in recordIDs {
            guard let record = records[recordID] else { continue }
            keywords.upsert(
                recordID: recordID, source: source,
                conversationKey: store.conversationKey(source: source, conversationID: record.conversationID),
                text: MemoryStore.searchableText(record.text, subject: record.subject)
            )
        }
    }

    /// Whether a never-remember entry covers this conversation. Also by the id an earlier build gave
    /// it: a mail thread became one conversation per audience (`thread|people`), and a New Outlook
    /// topic one per sender (`hx-topic:topic|sender`), so an entry saved as the whole thread or
    /// topic keeps covering every conversation it was split into.
    ///
    /// Every prefix that ends right before a "|" is checked, not only the last one: an address's
    /// local part and a sender (chosen by whoever sent the mail) may contain "|", and so may a
    /// thread or topic, so the split point cannot be found from the id. Checking each prefix can
    /// only exclude more, never less.
    static func isExcluded(conversationID: String, by excluded: Set<String>) -> Bool {
        guard !excluded.isEmpty else { return false }
        if excluded.contains(conversationID) { return true }
        var index = conversationID.startIndex
        while let bar = conversationID[index...].firstIndex(of: "|") {
            if excluded.contains(String(conversationID[..<bar])) { return true }
            index = conversationID.index(after: bar)
        }
        return false
    }

    private func retentionCutoff(_ configuration: MemoryConfiguration) -> Date? {
        configuration.privacy.retentionDays > 0
            ? now().addingTimeInterval(-Double(configuration.privacy.retentionDays) * 86_400) : nil
    }

    /// Forgets the conversations of `source` that it no longer has (`MemoryHistoryReading
    /// .liveConversationIDs`: documents deleted from their drive). Returns how many records went.
    @discardableResult
    func forget(source: String, conversationsNotIn live: Set<String>) throws -> Int {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !settingsUnreadable else { return 0 }
        let removed = try store.removeConversations(source: source, notIn: live)
        if !removed.isEmpty {
            bumpDataGeneration()
            index.remove(recordIDs: Set(removed))
            keywords.remove(recordIDs: Set(removed))
            refreshIndexStatus()
        }
        return removed.count
    }

    /// Removes what the privacy settings no longer allow (never-remember entries, messages past the
    /// retention limit) from the store and, by record id, from the indexes. The caller holds `writeLock`.
    private func purgeForPrivacy() throws {
        guard !settingsUnreadable else { return }
        let privacy = configuration.privacy
        try purge(excludedConversations: privacy.excludedConversations, excludedParticipants: privacy.excludedParticipants)
    }

    /// Removes the given exclusions and whatever is past the retention limit. The caller holds `writeLock`.
    private func purge(excludedConversations: [String], excludedParticipants: [String]) throws {
        let removed = try store.purge(
            excludedConversations: excludedConversations, excludedParticipants: excludedParticipants,
            olderThan: retentionCutoff(configuration)?.timeIntervalSince1970,
            keepingAllOf: MemorySourceCatalog.sourcesKeepingAllDates
        )
        guard !removed.isEmpty else { return }
        index.remove(recordIDs: Set(removed))
        keywords.remove(recordIDs: Set(removed))
        bumpDataGeneration()
        refreshIndexStatus()
        log("purged \(removed.count) messages for privacy settings")
    }

    /// The indexing loop's own purge, so an app that runs for weeks still forgets on time. Only
    /// retention: exclusions are enforced as messages arrive and when the settings change, and
    /// looking for them again would decrypt every conversation id under the store's lock.
    private func purgeExpired() {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !isStopped, !settingsUnreadable, configuration.privacy.retentionDays > 0 else { return }
        do {
            try purge(excludedConversations: [], excludedParticipants: [])
        } catch {
            log("retention purge failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Indexing

    func wakeIndexing() {
        wakeLock.lock()
        wakeRequested = true
        wakeLock.unlock()
    }

    private func takeWake() -> Bool {
        wakeLock.lock()
        defer { wakeLock.unlock() }
        let requested = wakeRequested
        wakeRequested = false
        return requested
    }

    private func indexingLoop() async {
        var embeddedThisRun = 0
        var runStarted = Date()
        var lastPurge = now()  // `start` purged just before this task began.
        while !Task.isCancelled {
            if now().timeIntervalSince(lastPurge) >= Self.retentionPurgeInterval {
                lastPurge = now()  // Also when it fails: the next try is the next interval's.
                purgeExpired()
            }
            let sources = enabledSources
            let pending = (try? store.unindexedCount(sources: sources)) ?? 0
            var current = await conditions()
            current.pendingPassages = pending
            switch EmbeddingSchedulePolicy.decide(current) {
            case .wait(let reason):
                if embeddedThisRun > 0 { log("indexed \(embeddedThisRun) passages") }
                embeddedThisRun = 0
                let setAside = (try? store.setAsideCount(sources: sources)) ?? 0
                updateStatus { status in
                    status.pendingMessages = pending
                    status.setAsideMessages = setAside
                    status.isIndexing = false
                    status.activity = Self.restingActivity(status, otherwise: pending == 0 ? "Up to date" : reason)
                }
                // Sleep up to 30 s, waking early when new messages arrive.
                for _ in 0..<30 where !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if takeWake() { break }
                }
            case .run:
                if embeddedThisRun == 0 { runStarted = Date() }
                var embedded = 0
                var failed = false
                do {
                    embedded = try await indexStep(sources: sources, pending: pending)
                } catch {
                    log("indexing step failed: \(error.localizedDescription)")
                    failed = true
                }
                embeddedThisRun += embedded
                let elapsed = Date().timeIntervalSince(runStarted)
                let remaining = (try? store.unindexedCount(sources: sources)) ?? 0
                let setAside = (try? store.setAsideCount(sources: sources)) ?? 0
                // Read first, as in `refreshIndexStatus`: no index lock inside the status lock.
                let passages = index.count
                let vectorBytes = index.byteSize
                let dimensions = index.dimensions
                let databaseBytes = databaseBytes()
                updateStatus { status in
                    status.passages = passages
                    status.vectorBytes = vectorBytes
                    status.dimensions = dimensions
                    status.databaseBytes = databaseBytes
                    status.pendingMessages = remaining
                    status.setAsideMessages = setAside
                    status.isIndexing = remaining > 0
                    status.passagesPerSecond = elapsed > 1 ? Double(embeddedThisRun) / elapsed : status.passagesPerSecond
                    status.activity = remaining > 0 ? "Indexing: \(remaining) messages to go"
                        : Self.restingActivity(status, otherwise: "Up to date")
                }
                if failed || (embedded == 0 && remaining >= pending) {
                    // The step failed, or nothing moved: the next one would likely find the same,
                    // so never go straight round again.
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                } else {
                    await Task.yield()
                }
            }
        }
    }

    /// What the pane says while nothing is being embedded.
    private static func restingActivity(_ status: MemoryEngineStatus, otherwise: String) -> String {
        status.keywordIndexReady ? otherwise : "Preparing keyword search"
    }

    /// One passage to embed: which message of the step it came from, its stored id, and its text.
    private struct PendingPassage {
        let message: Int
        let passageID: String
        let text: String
    }

    /// Embeds one step of unindexed messages and stores their vectors. Returns passages embedded.
    /// The schedule is asked again between native calls, so a suggestion that starts mid-step (or
    /// heat, or unplugging during a backlog) stops the rest of the step: the messages embedded
    /// whole so far are saved, the others stay pending.
    ///
    /// When a call fails for another reason than cancellation, its messages are embedded one at a
    /// time from there, and one that fails by itself is set aside: a single bad message must not
    /// keep the step, and everything older, from ever being indexed. Only if the model still
    /// embeds `probeText`, though: after a GPU failure every call can fail, and without that check
    /// the whole backlog would be set aside. Then the step throws and its messages stay pending.
    private func indexStep(sources: [String], pending: Int) async throws -> Int {
        let messages = try store.unindexedMessages(sources: sources, limit: Self.messagesPerStep)
        guard !messages.isEmpty else { return 0 }
        let settings = configuration.index
        var passages: [PendingPassage] = []
        for (position, message) in messages.enumerated() {
            let text = PassageChunker.passageText(
                timestamp: Date(timeIntervalSince1970: message.timestamp), sender: message.sender,
                isFromMe: message.isFromMe, subject: message.subject, text: message.text
            )
            for (number, chunk) in PassageChunker.chunks(text, size: settings.chunkSize, overlap: settings.chunkOverlap).enumerated() {
                let passageID = number == 0 ? message.recordID : "\(message.recordID)#\(number)"
                passages.append(PendingPassage(message: position, passageID: passageID, text: chunk))
            }
        }
        // `vectors` always covers a prefix of `passages`; a set-aside message's passages hold empty
        // placeholders in it, so the messages after it still count as embedded whole.
        var vectors: [[Float]] = []
        var setAside = Set<Int>()
        var embedded = 0
        var calls = 0
        // Messages up to this position are embedded one per call: a call that mixed them failed.
        var aloneThrough = -1
        while vectors.count < passages.count {
            guard !Task.isCancelled else { return 0 }
            if calls > 0 {
                var current = await conditions()
                current.pendingPassages = pending
                if case .wait = EmbeddingSchedulePolicy.decide(current) { break }
            }
            calls += 1
            let start = vectors.count
            let message = passages[start].message
            var slice = passages[start..<min(start + Self.passagesPerCall, passages.count)]
            if message <= aloneThrough { slice = slice.prefix { $0.message == message } }
            do {
                vectors += try embedding.embedPassages(slice.map(\.text))
                embedded += slice.count
            } catch where Self.blamesText(error) {
                guard let last = slice.last?.message, last == message else {
                    aloneThrough = slice.last?.message ?? message
                    continue
                }
                // Failed with no other message in the call: this one is why, unless the model itself
                // is failing. Asked for each message, so none is ever set aside in doubt.
                _ = try embedding.embedPassages([Self.probeText])
                let failed = messages[message]
                try store.setAside(recordIDs: [failed.recordID], textTags: [failed.recordID: failed.textTag])
                log("could not index \(failed.recordID), set aside: \(error.localizedDescription)")
                setAside.insert(message)
                let end = passages[start...].firstIndex { $0.message != message } ?? passages.count
                vectors += Array(repeating: [], count: end - start)
            }
        }
        let whole = Self.wholeMessages(passageMessages: passages.map(\.message), embedded: vectors.count,
                                       messageCount: messages.count)
        guard whole > 0 else { return 0 }  // Nothing kept, so nothing counts as embedded.
        var grouped: [Int: [(passageID: String, vector: [UInt16])]] = [:]
        for (passage, vector) in zip(passages, vectors) where passage.message < whole && !setAside.contains(passage.message) {
            grouped[passage.message, default: []].append((passage.passageID, HalfPrecision.encode(vector)))
        }
        let isSaved = try saveStep(messages.prefix(whole).enumerated().filter { !setAside.contains($0.offset) }
            .map { (message: $0.element, passages: grouped[$0.offset] ?? []) }, cutWith: settings)
        return isSaved ? embedded : 0
    }

    /// Whether a failed passage call may be the fault of the texts it was given. A cancelled call or
    /// a model that is not loaded (memory is stopping) says nothing about them, and must not set
    /// messages aside.
    private static func blamesText(_ error: Error) -> Bool {
        switch error {
        case EmbeddingCore.EmbeddingError.cancelled, EmbeddingCore.EmbeddingError.notLoaded,
             EmbeddingCore.EmbeddingError.loadFailed, is CancellationError:
            return false
        default:
            return true
        }
    }

    /// Stores a step's vectors and adds them to the index. Under `writeLock`, so a removal cannot
    /// fall between the two and leave the index holding a message the store no longer has.
    ///
    /// Saves nothing and returns false when passages are cut differently by now than `cutWith` says:
    /// the change made every message pending, and saving these would mark them indexed with passages
    /// of the old size for good. `updateConfiguration` changes both under the same lock.
    private func saveStep(
        _ entries: [(message: MemoryStore.StoredMessage, passages: [(passageID: String, vector: [UInt16])])],
        cutWith settings: MemoryIndexSettings
    ) throws -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        let current = configuration.index
        guard current.chunkSize == settings.chunkSize, current.chunkOverlap == settings.chunkOverlap else { return false }
        // Only messages unchanged since they were read are saved (one edited during the step
        // stays pending).
        let saved = try store.saveIndexEntries(entries, model: modelIdentifier)
        index.upsert(entries.filter { saved.contains($0.message.recordID) }.flatMap { entry in
            entry.passages.map {
                MemoryStore.StoredVector(passageID: $0.passageID, recordID: entry.message.recordID, source: entry.message.source,
                                         conversationKey: entry.message.conversationKey, timestamp: entry.message.timestamp,
                                         vector: $0.vector)
            }
        })
        return true
    }

    /// How many of a step's messages (in order) have every passage embedded, when the first
    /// `embedded` passages were (`passageMessages[i]` is the message passage `i` belongs to). A
    /// message with no passages at all counts once those before it are done.
    static func wholeMessages(passageMessages: [Int], embedded: Int, messageCount: Int) -> Int {
        guard embedded < passageMessages.count else { return messageCount }
        return passageMessages[embedded]
    }

    // MARK: - Search

    /// A suggestion's search: the conversation the window names, then, only when that has too few
    /// matches, conversations with exactly the same people. An unknown or ambiguous conversation
    /// returns nothing, never wider results. A mail's search goes by its recipients instead
    /// (`audienceSearch`).
    func search(query: String, scope: Scope, topK: Int? = nil) -> MemorySearchResult {
        let started = Date()
        let topK = min(max(topK ?? configuration.index.topK, 1), 20)
        let enabled = Set(enabledSources)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        // Before the exploring search: a scope that names an audience is never widened past it.
        if let audience = scope.audience, scope.conversation == nil {
            let hits = audienceSearch(query: trimmed, audience: audience, sources: enabled.intersection(scope.sources), topK: topK)
            return result("audience", nil, hits, started)
        }

        if scope.global {
            let wanted = scope.sources.isEmpty ? enabled : enabled.intersection(scope.sources)
            let hits = hybrid(query: trimmed, task: .conversationContext, topK: topK,
                              filter: .sources(wanted),
                              keyword: { self.keywordRecordIDs(query: trimmed, sources: wanted, limit: topK * 3) })
            return result("global", nil, hits, started)
        }

        guard let conversation = resolve(scope, enabled: enabled) else { return result("none", nil, [], started) }
        let ownKey = store.conversationKey(source: conversation.source, conversationID: conversation.conversationId)
        let own = [(source: conversation.source, conversationKey: ownKey)]
        var hits = scopedHybrid(query: trimmed, conversations: own, topK: topK)
        var scopeName = "conversation"
        if hits.count < topK, !conversation.participants.isEmpty {
            let people = Set(conversation.participants.map(ParticipantNormalizer.normalize))
            let seenBy = (try? store.conversationsSeenBy(
                audience: conversation.participants, excluding: (conversation.source, ownKey), sources: enabled, limit: nil
            )) ?? []
            // A chat contact can be known by a mail address. Mail then follows the same rule as for a
            // mail being written: its stored people alone do not say who got it. Limited afterwards,
            // as in `audienceSearch`.
            let related = Array(seenBy.lazy.filter {
                !Self.mailSources.contains($0.source) || self.isMail($0, exactlyWith: people)
            }.prefix(MemoryStore.sameAudienceLimit))
            if !related.isEmpty {
                let seen = Set(hits.map(\.recordId))
                let extra = scopedHybrid(query: trimmed, conversations: related, topK: topK - hits.count)
                    .filter { !seen.contains($0.recordId) }
                if !extra.isEmpty {
                    scopeName = "person"
                    hits += extra
                }
            }
        }
        return result(scopeName, conversation, hits, started)
    }

    /// An answer's search: facts from any conversation of `sources` (the user's answer sources) and
    /// from the conversation being answered, never the question itself (`excludingRecordIDs`).
    /// Unlike a suggestion's search this crosses conversations by design; `AnswerCoordinator`
    /// shows every fact's origin on the card and marks the ones from other conversations.
    func answerSearch(
        question: String, sources: [String], currentConversation: (source: String, conversationID: String)?,
        excludingRecordIDs: Set<String>, topK: Int = 6
    ) -> MemorySearchResult {
        let started = Date()
        let enabled = Set(enabledSources)
        // Never a source that cannot answer (Calendar), whatever the caller passes.
        let allowedSources = enabled.intersection(sources.filter(MemorySourceCatalog.canAnswer))
        let currentKey = currentConversation.flatMap {
            enabled.contains($0.source)
                ? (source: $0.source, conversationKey: store.conversationKey(source: $0.source, conversationID: $0.conversationID))
                : nil
        }
        let hits = hybrid(
            query: question, task: .answerQuestion, topK: topK,
            filter: .sources(
                allowedSources,
                plus: currentKey.map { MemoryConversationReference(source: $0.source, conversationKey: $0.conversationKey) },
                excludingRecordIDs: excludingRecordIDs
            ),
            keyword: {
                var ids = self.keywordRecordIDs(query: question, sources: allowedSources, limit: topK * 3)
                if let currentKey {
                    ids += try self.keywordRecordIDs(query: question, conversations: [currentKey], limit: topK)
                }
                return ids.filter { !excludingRecordIDs.contains($0) }
            },
            recencyBoost: true
        )
        let conversation = currentConversation.flatMap { try? store.conversation(source: $0.source, conversationID: $0.conversationID) }
        return result("answer", conversation, hits, started)
    }

    /// The latest messages of one conversation, newest first: where answers read the question a
    /// chat is waiting on.
    func latestMessages(source: String, conversationID: String, limit: Int) -> [MemoryStore.StoredMessage] {
        let key = store.conversationKey(source: source, conversationID: conversationID)
        return (try? store.recentMessages(conversations: [(source, key)], limit: limit)) ?? []
    }

    /// The conversations of enabled `sources` a title names (all of them: the caller decides what
    /// an ambiguous title means).
    func findConversations(title: String, sources: [String]) -> [MemoryConversation] {
        let enabled = Set(enabledSources)
        return ((try? store.findConversations(title: title, sources: sources)) ?? []).filter { enabled.contains($0.source) }
    }

    func recentConversations(sources: [String], limit: Int) -> [MemoryConversation] {
        let enabled = Set(enabledSources)
        return (try? store.recentConversations(sources: sources.filter(enabled.contains), limit: limit)) ?? []
    }

    var status: MemoryEngineStatus {
        statusLock.lock()
        defer { statusLock.unlock() }
        return statusValue
    }

    // MARK: - Search internals

    /// Stored mail of `sources` whose people are exactly `audience`. Nothing else is tried when that
    /// finds little: anything wider was read by someone who does not get this mail, or not read by
    /// someone who does.
    private func audienceSearch(query: String, audience: [String], sources: Set<String>, topK: Int) -> [MemorySearchResult.Hit] {
        let people = Set(audience.map(ParticipantNormalizer.normalize))
        // The store skips a blank name; here it would mean a recipient who was not understood.
        guard !people.isEmpty, !people.contains("") else { return [] }
        let seen = (try? store.conversationsSeenBy(
            audience: audience, excluding: nil, sources: sources.intersection(Self.mailSources), limit: nil
        )) ?? []
        // Limited after the refusals, or old conversations that cannot be used would take the places
        // of ones that can. Lazy, so ids are decrypted only until there are enough.
        let conversations = Array(seen.lazy.filter { self.isMail($0, exactlyWith: people) }.prefix(MemoryStore.sameAudienceLimit))
        guard !conversations.isEmpty else { return [] }
        return scopedHybrid(query: query, conversations: conversations, topK: topK)
    }

    /// Whether a stored mail conversation's id says it was with exactly `people`
    /// (`MailAudience.isConversation`). Decrypts the id.
    private func isMail(_ conversation: (source: String, conversationKey: String), exactlyWith people: Set<String>) -> Bool {
        MailAudience.isConversation(
            store.conversationName(source: conversation.source, conversationKey: conversation.conversationKey).id, exactlyWith: people
        )
    }

    /// The conversation a scope names: an exact id, or a title matched only within the app's
    /// sources. A title shared by several conversations cannot say which one is being written in,
    /// and guessing would hand one conversation's messages to another, so ambiguous means none.
    private func resolve(_ scope: Scope, enabled: Set<String>) -> MemoryConversation? {
        if let exact = scope.conversation {
            guard enabled.contains(exact.source) else { return nil }
            return try? store.conversation(source: exact.source, conversationID: exact.conversationID)
        }
        // A mail subject never names a thread: it does not say who the mail is for. Only a scope's
        // `audience` does, and that never comes here (see `ConversationScopeResolver.scope`).
        let sources = scope.sources.filter { enabled.contains($0) && !Self.mailSources.contains($0) }
        guard let title = scope.title, !title.isEmpty, !sources.isEmpty,
              let found = try? store.findConversations(title: title, sources: sources) else { return nil }
        if found.count > 1 { log("title matches \(found.count) conversations; not using memory") }
        return found.count == 1 ? found[0] : nil
    }

    private func scopedHybrid(
        query: String, conversations: [(source: String, conversationKey: String)], topK: Int
    ) -> [MemorySearchResult.Hit] {
        hybrid(
            query: query, task: .conversationContext, topK: topK,
            filter: .conversations(conversations.map {
                MemoryConversationReference(source: $0.source, conversationKey: $0.conversationKey)
            }),
            keyword: { try self.keywordRecordIDs(query: query, conversations: conversations, limit: topK * 3) }
        )
    }

    /// The keyword ranking of the given conversations' messages. Until the index is built, their
    /// recent messages are decrypted and ranked: few enough for that, unlike whole sources.
    private func keywordRecordIDs(
        query: String, conversations: [(source: String, conversationKey: String)], limit: Int
    ) throws -> [String] {
        guard keywords.isReady else {
            return try store.keywordSearch(query: query, conversations: conversations, limit: limit).map(\.recordID)
        }
        return keywords.search(query: query, conversations: conversations.map {
            MemoryConversationReference(source: $0.source, conversationKey: $0.conversationKey)
        }, limit: limit)
    }

    /// The keyword ranking of whole sources. Nothing until the index is built: ranking a part of
    /// the messages would pass off the wrong ones as the best.
    private func keywordRecordIDs(query: String, sources: Set<String>, limit: Int) -> [String] {
        keywords.isReady ? keywords.search(query: query, sources: Array(sources), limit: limit) : []
    }

    /// Vector and keyword rankings, fused. The vector side is filtered before scoring, so nothing
    /// outside the filter can be returned; the keyword side is given ids already restricted.
    /// `recencyBoost` (answers) lifts newer facts among similarly relevant ones.
    private func hybrid(
        query: String, task: EmbeddingCore.QueryTask, topK: Int,
        filter: MemorySearchFilter, keyword: () throws -> [String], recencyBoost: Bool = false
    ) -> [MemorySearchResult.Hit] {
        let weight = configuration.index.vectorWeight
        var vectorRanked: [String] = []
        var similarity: [String: Float] = [:]
        let embeddingStarted = Date()
        if weight > 0, !index.isEmpty, let queryVector = try? embedding.embedQuery(query, task: task) {
            let milliseconds = Date().timeIntervalSince(embeddingStarted) * 1000
            updateStatus { $0.queryEmbeddingLatency.record(milliseconds) }
            for (entry, score) in index.search(queryVector, limit: max(topK * 3, 12), filter: filter) {
                if similarity[entry.recordID] == nil { vectorRanked.append(entry.recordID) }
                similarity[entry.recordID] = max(similarity[entry.recordID] ?? -1, score)
            }
        }
        var keywordRanked: [String] = []
        if weight < 1 {
            var seen = Set<String>()
            keywordRanked = ((try? keyword()) ?? []).filter { seen.insert($0).inserted }
        }
        var fused = ReciprocalRankFusion.fuse(vector: vectorRanked, keyword: keywordRanked, vectorWeight: weight)
        var messages: [String: MemoryStore.StoredMessage] = [:]
        for item in fused.prefix(topK * 3) {
            if let message = try? store.message(recordID: item.id) { messages[item.id] = message }
        }
        if recencyBoost {
            fused = Self.boostingRecent(fused, timestamps: messages.mapValues(\.timestamp), now: Date().timeIntervalSince1970)
        }
        return fused.compactMap { item -> MemorySearchResult.Hit? in
            guard let message = messages[item.id] else { return nil }  // Deleted since it was indexed.
            let found = (similarity[item.id] != nil, keywordRanked.contains(item.id))
            return MemorySearchResult.Hit(
                recordId: message.recordID, source: message.source, conversationId: message.conversationID,
                conversationTitle: store.conversationName(source: message.source, conversationKey: message.conversationKey).title,
                sender: message.sender, isFromMe: message.isFromMe, timestamp: message.timestamp, subject: message.subject,
                text: message.text, score: item.score, similarity: Double(similarity[item.id] ?? 0),
                via: found.0 && found.1 ? "both" : (found.0 ? "vector" : "keyword")
            )
        }.prefix(topK).map { $0 }
    }

    /// Among similarly relevant facts, the more recent is more likely to still be true: up to 15%
    /// more score, fading over about two months.
    private static func boostingRecent(
        _ fused: [(id: String, score: Double)], timestamps: [String: Double], now: Double
    ) -> [(id: String, score: Double)] {
        let boosted: [(id: String, score: Double)] = fused.map { (item: (id: String, score: Double)) -> (id: String, score: Double) in
            let age: Double = max(0, now - (timestamps[item.id] ?? 0)) / 86_400
            return (id: item.id, score: item.score * (1 + 0.15 * exp(-age / 60)))
        }
        return boosted.sorted { $0.score > $1.score }
    }

    private func result(
        _ scope: String, _ conversation: MemoryConversation?, _ hits: [MemorySearchResult.Hit], _ started: Date
    ) -> MemorySearchResult {
        let milliseconds = Date().timeIntervalSince(started) * 1000
        updateStatus { $0.searchLatency.record(milliseconds) }
        return MemorySearchResult(scope: scope, conversation: conversation, elapsedMs: milliseconds, hits: hits)
    }

    // MARK: - Status and logging

    private func updateStatus(_ change: (inout MemoryEngineStatus) -> Void) {
        statusLock.lock()
        var status = statusValue
        change(&status)
        let changed = status != statusValue
        statusValue = status
        statusLock.unlock()
        if changed { onStatusChange?(status) }
    }

    private func log(_ message: String) {
        CotabbyLogger.app.info("Memory: \(message)", metadata: ["category": .string("memory")])
    }
}
