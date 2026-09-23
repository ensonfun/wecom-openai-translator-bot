import Foundation
import SQLite3

public extension Notification.Name {
    static let translatorLearningDebugDidChange = Notification.Name(
        "translatorLearningDebugDidChange"
    )
}

public enum LearningDebugRequestStatus: String, Codable, Equatable, Sendable {
    case running
    case completed
    case failed
}

public struct LearningTokenUsage: Codable, Equatable, Sendable {
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let totalTokens: Int?
    public let cachedInputTokens: Int?
    public let reasoningOutputTokens: Int?

    public init(
        inputTokens: Int?,
        outputTokens: Int?,
        totalTokens: Int?,
        cachedInputTokens: Int?,
        reasoningOutputTokens: Int?
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.cachedInputTokens = cachedInputTokens
        self.reasoningOutputTokens = reasoningOutputTokens
    }
}

public struct LearningDebugEntry: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let flow: String
    public let model: String
    public let instructions: String
    public let input: String
    public let response: String?
    public let tokenUsage: LearningTokenUsage?
    public let status: LearningDebugRequestStatus
    public let attempt: Int
    public let openAIResponseID: String?
    public let openAIStatus: String?
    public let pollCount: Int
    public let startedAt: Date
    public let updatedAt: Date
    public let durationMilliseconds: Int?
    public let errorMessage: String?

    public init(
        id: UUID,
        flow: String,
        model: String,
        instructions: String,
        input: String,
        response: String?,
        tokenUsage: LearningTokenUsage?,
        status: LearningDebugRequestStatus,
        attempt: Int,
        openAIResponseID: String?,
        openAIStatus: String?,
        pollCount: Int,
        startedAt: Date,
        updatedAt: Date,
        durationMilliseconds: Int?,
        errorMessage: String?
    ) {
        self.id = id
        self.flow = flow
        self.model = model
        self.instructions = instructions
        self.input = input
        self.response = response
        self.tokenUsage = tokenUsage
        self.status = status
        self.attempt = attempt
        self.openAIResponseID = openAIResponseID
        self.openAIStatus = openAIStatus
        self.pollCount = pollCount
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.durationMilliseconds = durationMilliseconds
        self.errorMessage = errorMessage
    }
}

public final class LearningDebugStore: @unchecked Sendable {
    public static let shared = LearningDebugStore()

    public let databaseURL: URL

    private let lock = NSLock()
    private let maxEntries: Int
    private var entriesByID: [UUID: LearningDebugEntry] = [:]

    public init(maxEntries: Int = 200, directoryURL: URL? = nil) {
        self.maxEntries = max(1, maxEntries)
        let directory = directoryURL
            ?? FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first!
                .appendingPathComponent("MacTranslator", isDirectory: true)
        databaseURL = directory.appendingPathComponent(
            "learning-debug.sqlite3",
            isDirectory: false
        )
        restorePersistedEntries()
    }

    public func requestStarted(
        requestID: UUID,
        flow: String,
        model: String,
        instructions: String,
        input: String,
        attempt: Int
    ) {
        guard Self.isLearningFlow(flow) else { return }
        let now = Date()
        lock.lock()
        let existing = entriesByID[requestID]
        let entry = LearningDebugEntry(
            id: requestID,
            flow: flow,
            model: model,
            instructions: instructions,
            input: input,
            response: existing?.response,
            tokenUsage: existing?.tokenUsage,
            status: .running,
            attempt: attempt,
            openAIResponseID: existing?.openAIResponseID,
            openAIStatus: existing?.openAIStatus,
            pollCount: existing?.pollCount ?? 0,
            startedAt: existing?.startedAt ?? now,
            updatedAt: now,
            durationMilliseconds: existing?.durationMilliseconds,
            errorMessage: nil
        )
        entriesByID[requestID] = entry
        persistBestEffort(entry)
        trimIfNeeded()
        lock.unlock()
        notifyObservers()
    }

    public func backgroundStatusUpdated(
        requestID: UUID,
        responseID: String?,
        status: String?,
        pollCount: Int,
        durationMilliseconds: Int
    ) {
        let now = Date()
        lock.lock()
        guard let existing = entriesByID[requestID] else {
            lock.unlock()
            return
        }
        let entry = LearningDebugEntry(
            id: existing.id,
            flow: existing.flow,
            model: existing.model,
            instructions: existing.instructions,
            input: existing.input,
            response: existing.response,
            tokenUsage: existing.tokenUsage,
            status: existing.status,
            attempt: existing.attempt,
            openAIResponseID: responseID ?? existing.openAIResponseID,
            openAIStatus: status ?? existing.openAIStatus,
            pollCount: pollCount,
            startedAt: existing.startedAt,
            updatedAt: now,
            durationMilliseconds: durationMilliseconds,
            errorMessage: existing.errorMessage
        )
        entriesByID[requestID] = entry
        persistBestEffort(entry)
        lock.unlock()
        notifyObservers()
    }

    public func requestCompleted(
        requestID: UUID,
        response: String,
        tokenUsage: LearningTokenUsage?,
        attempt: Int,
        durationMilliseconds: Int
    ) {
        update(
            requestID: requestID,
            response: response,
            tokenUsage: tokenUsage,
            status: .completed,
            attempt: attempt,
            durationMilliseconds: durationMilliseconds,
            errorMessage: nil
        )
    }

    public func requestFailed(
        requestID: UUID,
        response: String?,
        tokenUsage: LearningTokenUsage? = nil,
        attempt: Int,
        durationMilliseconds: Int,
        errorMessage: String
    ) {
        update(
            requestID: requestID,
            response: response,
            tokenUsage: tokenUsage,
            status: .failed,
            attempt: attempt,
            durationMilliseconds: durationMilliseconds,
            errorMessage: errorMessage
        )
    }

    public func entries() -> [LearningDebugEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entriesByID.values.sorted {
            if $0.updatedAt == $1.updatedAt {
                return $0.id.uuidString > $1.id.uuidString
            }
            return $0.updatedAt > $1.updatedAt
        }
    }

    public func clear() {
        lock.lock()
        entriesByID.removeAll()
        clearPersistedEntriesBestEffort()
        lock.unlock()
        notifyObservers()
    }

    private func update(
        requestID: UUID,
        response: String?,
        tokenUsage: LearningTokenUsage?,
        status: LearningDebugRequestStatus,
        attempt: Int,
        durationMilliseconds: Int,
        errorMessage: String?
    ) {
        let now = Date()
        lock.lock()
        guard let existing = entriesByID[requestID] else {
            lock.unlock()
            return
        }
        let entry = LearningDebugEntry(
            id: existing.id,
            flow: existing.flow,
            model: existing.model,
            instructions: existing.instructions,
            input: existing.input,
            response: response ?? existing.response,
            tokenUsage: tokenUsage ?? existing.tokenUsage,
            status: status,
            attempt: attempt,
            openAIResponseID: existing.openAIResponseID,
            openAIStatus: existing.openAIStatus,
            pollCount: existing.pollCount,
            startedAt: existing.startedAt,
            updatedAt: now,
            durationMilliseconds: durationMilliseconds,
            errorMessage: errorMessage
        )
        entriesByID[requestID] = entry
        persistBestEffort(entry)
        lock.unlock()
        notifyObservers()
    }

    private func trimIfNeeded() {
        guard entriesByID.count > maxEntries else { return }
        let entriesToRemove = entriesByID.values
            .sorted {
                if $0.updatedAt == $1.updatedAt {
                    return $0.id.uuidString < $1.id.uuidString
                }
                return $0.updatedAt < $1.updatedAt
            }
            .prefix(entriesByID.count - maxEntries)
        for entry in entriesToRemove {
            entriesByID.removeValue(forKey: entry.id)
        }
    }

    private func restorePersistedEntries() {
        do {
            let restored = try withDatabase { database in
                try trimPersistedEntries(database)
                let statement = try prepare(
                    """
                    SELECT entry_json
                    FROM learning_debug_entries
                    ORDER BY updated_at DESC, request_id DESC
                    LIMIT \(maxEntries);
                    """,
                    database: database
                )
                defer { sqlite3_finalize(statement) }
                var entries: [LearningDebugEntry] = []
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let json = columnText(statement, at: 0),
                          let data = json.data(using: .utf8),
                          let entry = try? decoder.decode(LearningDebugEntry.self, from: data)
                    else { continue }
                    entries.append(entry)
                }
                return entries
            }
            let restoredAt = Date()
            for entry in restored {
                if entry.status == .running {
                    let interrupted = LearningDebugEntry(
                        id: entry.id,
                        flow: entry.flow,
                        model: entry.model,
                        instructions: entry.instructions,
                        input: entry.input,
                        response: entry.response,
                        tokenUsage: entry.tokenUsage,
                        status: .failed,
                        attempt: entry.attempt,
                        openAIResponseID: entry.openAIResponseID,
                        openAIStatus: entry.openAIStatus,
                        pollCount: entry.pollCount,
                        startedAt: entry.startedAt,
                        updatedAt: restoredAt,
                        durationMilliseconds: entry.durationMilliseconds,
                        errorMessage: "The app restarted before this Learn request finished."
                    )
                    entriesByID[interrupted.id] = interrupted
                    persistBestEffort(interrupted)
                } else {
                    entriesByID[entry.id] = entry
                }
            }
            trimIfNeeded()
        } catch {
            // Debug persistence must never prevent the app from launching.
        }
    }

    private func persistBestEffort(_ entry: LearningDebugEntry) {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let json = String(decoding: try encoder.encode(entry), as: UTF8.self)
            try withDatabase { database in
                let statement = try prepare(
                    """
                    INSERT INTO learning_debug_entries (request_id, updated_at, entry_json)
                    VALUES (?, ?, ?)
                    ON CONFLICT(request_id) DO UPDATE SET
                        updated_at = excluded.updated_at,
                        entry_json = excluded.entry_json;
                    """,
                    database: database
                )
                defer { sqlite3_finalize(statement) }
                try bind(entry.id.uuidString, at: 1, to: statement, database: database)
                try bind(
                    entry.updatedAt.timeIntervalSince1970,
                    at: 2,
                    to: statement,
                    database: database
                )
                try bind(json, at: 3, to: statement, database: database)
                try stepDone(statement, database: database)
                try trimPersistedEntries(database)
            }
        } catch {
            // Keep the in-memory debug entry even if persistence is unavailable.
        }
    }

    private func clearPersistedEntriesBestEffort() {
        try? withDatabase { database in
            try execute("DELETE FROM learning_debug_entries;", database: database)
        }
    }

    private func trimPersistedEntries(_ database: OpaquePointer) throws {
        try execute(
            """
            DELETE FROM learning_debug_entries
            WHERE request_id NOT IN (
                SELECT request_id
                FROM learning_debug_entries
                ORDER BY updated_at DESC, request_id DESC
                LIMIT \(maxEntries)
            );
            """,
            database: database
        )
    }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) }
                ?? "Unable to open Learn Debug database"
            if let database { sqlite3_close(database) }
            throw LearningDebugPersistenceError(message: message)
        }
        defer {
            sqlite3_close(database)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: databaseURL.path
            )
        }
        sqlite3_busy_timeout(database, 2_000)
        try execute("PRAGMA secure_delete=ON;", database: database)
        try execute(
            """
            CREATE TABLE IF NOT EXISTS learning_debug_entries (
                request_id TEXT PRIMARY KEY NOT NULL,
                updated_at REAL NOT NULL,
                entry_json TEXT NOT NULL
            );
            """,
            database: database
        )
        try execute(
            """
            CREATE INDEX IF NOT EXISTS learning_debug_entries_updated_idx
            ON learning_debug_entries(updated_at DESC);
            """,
            database: database
        )
        return try body(database)
    }

    private func execute(_ sql: String, database: OpaquePointer) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorPointer)
        guard result != SQLITE_OK else { return }
        let message = errorPointer.map { String(cString: $0) }
            ?? String(cString: sqlite3_errmsg(database))
        sqlite3_free(errorPointer)
        throw LearningDebugPersistenceError(message: message)
    }

    private func prepare(_ sql: String, database: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw LearningDebugPersistenceError(
                message: String(cString: sqlite3_errmsg(database))
            )
        }
        return statement
    }

    private func bind(
        _ value: String,
        at index: Int32,
        to statement: OpaquePointer,
        database: OpaquePointer
    ) throws {
        let result = value.withCString { pointer in
            sqlite3_bind_text(statement, index, pointer, -1, learningDebugSQLiteTransient)
        }
        guard result == SQLITE_OK else {
            throw LearningDebugPersistenceError(
                message: String(cString: sqlite3_errmsg(database))
            )
        }
    }

    private func bind(
        _ value: Double,
        at index: Int32,
        to statement: OpaquePointer,
        database: OpaquePointer
    ) throws {
        guard sqlite3_bind_double(statement, index, value) == SQLITE_OK else {
            throw LearningDebugPersistenceError(
                message: String(cString: sqlite3_errmsg(database))
            )
        }
    }

    private func stepDone(_ statement: OpaquePointer, database: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw LearningDebugPersistenceError(
                message: String(cString: sqlite3_errmsg(database))
            )
        }
    }

    private func columnText(_ statement: OpaquePointer, at index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let pointer = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: pointer)
    }

    private func notifyObservers() {
        NotificationCenter.default.post(
            name: .translatorLearningDebugDidChange,
            object: self
        )
    }

    private static func isLearningFlow(_ flow: String) -> Bool {
        flow.hasPrefix("learning_")
    }
}

private struct LearningDebugPersistenceError: Error {
    let message: String
}

private let learningDebugSQLiteTransient = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)
