import Foundation
import GRDB

nonisolated struct LocalChatSession: Sendable, Identifiable {
    let id: UUID
    let model: RefinementModelDescriptor
    let updatedAt: Date
}

nonisolated struct LocalChatTurn: Sendable, Identifiable {
    enum Status: String, Sendable { case generating, completed, limited, interrupted, failed }

    let id: UUID
    let sequence: Int
    let user: String
    let assistant: String
    let status: Status
}

actor LocalChatStore {
    struct Draft: Sendable {
        let sessionID: UUID
        let retry: UUID?
        let sequence: Int
        let user: String
    }

    struct Attempt: Sendable {
        let sessionID: UUID
        let turnID: UUID
        let id: UUID
        let sequence: Int
        let user: String
    }

    private let directory: URL
    private var database: DatabaseQueue?

    init(directory: URL) {
        self.directory = directory
    }

    func create(model: RefinementModelDescriptor) throws -> LocalChatSession {
        let session = LocalChatSession(id: UUID(), model: model, updatedAt: Date())
        try open().write { db in
            try db.execute(sql: "INSERT INTO sessions VALUES (?, ?, ?)",
                           arguments: [session.id.uuidString, model.rawValue, session.updatedAt.timeIntervalSince1970])
        }
        return session
    }

    func sessions() throws -> [LocalChatSession] {
        try open().read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM sessions ORDER BY updatedAt DESC").map { row in
                guard let uuid = UUID(uuidString: row["id"]),
                      let model = RefinementModelDescriptor(rawValue: row["model"]) else { throw LocalChatError.storage }
                return LocalChatSession(id: uuid, model: model, updatedAt: Date(timeIntervalSince1970: row["updatedAt"]))
            }
        }
    }

    func model(for sessionID: UUID) throws -> RefinementModelDescriptor {
        try open().read { db in
            guard let rawValue = try String.fetchOne(db, sql: "SELECT model FROM sessions WHERE id = ?",
                                                     arguments: [sessionID.uuidString]),
                  let model = RefinementModelDescriptor(rawValue: rawValue) else { throw LocalChatError.missingSession }
            return model
        }
    }

    func setModel(_ model: RefinementModelDescriptor, for sessionID: UUID) throws {
        try open().write { db in
            try db.execute(sql: "UPDATE sessions SET model = ? WHERE id = ?", arguments: [model.rawValue, sessionID.uuidString])
            guard db.changesCount == 1 else { throw LocalChatError.missingSession }
        }
    }

    func delete(_ sessionID: UUID) throws {
        try open().write { db in
            try db.execute(sql: "DELETE FROM sessions WHERE id = ?", arguments: [sessionID.uuidString])
        }
    }

    func turns(in sessionID: UUID, before sequence: Int = Int.max, limit: Int = 40,
               contextOnly: Bool = false) throws -> [LocalChatTurn] {
        let statusFilter = contextOnly ? " AND status IN ('completed', 'limited')" : ""
        return try open().read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM turns WHERE sessionID = ? AND sequence < ?\(statusFilter)
                ORDER BY sequence DESC LIMIT ?
                """, arguments: [sessionID.uuidString, sequence, min(max(1, limit), 100)]).reversed().map { row in
                    guard let id = UUID(uuidString: row["id"]),
                          let status = LocalChatTurn.Status(rawValue: row["status"]) else { throw LocalChatError.storage }
                    return LocalChatTurn(id: id, sequence: row["sequence"], user: row["user"],
                                         assistant: row["assistant"], status: status)
                }
        }
    }

    func draft(in sessionID: UUID, message: String?, retry: UUID?) throws -> Draft {
        try open().read { db in
            let session = sessionID.uuidString
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM sessions WHERE id = ?)",
                                    arguments: [session]) == true else { throw LocalChatError.missingSession }
            let next = try Self.nextSequence(in: sessionID, db: db)
            if let retry {
                guard let user = try String.fetchOne(db, sql: """
                    SELECT user FROM turns WHERE sessionID = ? AND id = ? AND sequence = ? AND status <> 'generating'
                    """, arguments: [session, retry.uuidString, next - 1]) else { throw LocalChatError.retryUnavailable }
                return Draft(sessionID: sessionID, retry: retry, sequence: next - 1, user: user)
            }
            guard let message else { throw LocalChatError.emptyMessage }
            return Draft(sessionID: sessionID, retry: nil, sequence: next, user: message)
        }
    }

    func start(_ draft: Draft) throws -> Attempt {
        let attemptID = UUID()
        let turnID = draft.retry ?? UUID()
        let session = draft.sessionID.uuidString
        return try open().write { db in
            let next = try Self.nextSequence(in: draft.sessionID, db: db)
            if let retry = draft.retry {
                guard draft.sequence == next - 1 else { throw LocalChatError.retryUnavailable }
                try db.execute(sql: """
                    UPDATE turns SET attempt = ?, assistant = '', status = 'generating'
                    WHERE sessionID = ? AND id = ? AND sequence = ? AND status <> 'generating'
                    """, arguments: [attemptID.uuidString, session, retry.uuidString, draft.sequence])
                guard db.changesCount == 1 else { throw LocalChatError.retryUnavailable }
            } else {
                guard draft.sequence == next else { throw LocalInferenceError.busy }
                try db.execute(sql: "INSERT INTO turns VALUES (?, ?, ?, ?, ?, '', 'generating')",
                               arguments: [session, draft.sequence, turnID.uuidString, attemptID.uuidString, draft.user])
            }
            try db.execute(sql: "UPDATE sessions SET updatedAt = ? WHERE id = ?",
                           arguments: [Date().timeIntervalSince1970, session])
            return Attempt(sessionID: draft.sessionID, turnID: turnID, id: attemptID, sequence: draft.sequence, user: draft.user)
        }
    }

    private static func nextSequence(in sessionID: UUID, db: Database) throws -> Int {
        (try Int.fetchOne(db, sql: "SELECT MAX(sequence) FROM turns WHERE sessionID = ?",
                          arguments: [sessionID.uuidString]) ?? 0) + 1
    }

    func save(_ attempt: Attempt, assistant: String, status: LocalChatTurn.Status) throws {
        try open().write { db in
            try db.execute(sql: """
                UPDATE turns SET assistant = ?, status = ?
                WHERE id = ? AND attempt = ? AND status = 'generating'
                """, arguments: [assistant, status.rawValue, attempt.turnID.uuidString, attempt.id.uuidString])
            guard db.changesCount == 1 else { throw CancellationError() }
        }
    }

    private func open() throws -> DatabaseQueue {
        if let database { return database }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw LocalChatError.storage
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var protectedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protectedDirectory.setResourceValues(values)

        let url = directory.appendingPathComponent("chat.sqlite")
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { throw LocalChatError.storage }
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA secure_delete = ON")
            try db.execute(sql: "PRAGMA synchronous = FULL")
        }
        let db = try DatabaseQueue(path: url.path, configuration: configuration)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("local-chat-v1") { db in
            try db.execute(sql: """
                CREATE TABLE sessions (
                    id TEXT PRIMARY KEY NOT NULL,
                    model TEXT NOT NULL,
                    updatedAt REAL NOT NULL
                );
                CREATE TABLE turns (
                    sessionID TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
                    sequence INTEGER NOT NULL,
                    id TEXT NOT NULL UNIQUE,
                    attempt TEXT NOT NULL,
                    user TEXT NOT NULL,
                    assistant TEXT NOT NULL,
                    status TEXT NOT NULL CHECK (status IN ('generating', 'completed', 'limited', 'interrupted', 'failed')),
                    PRIMARY KEY (sessionID, sequence)
                );
                """)
        }
        try migrator.migrate(db)
        try db.write { try $0.execute(sql: "UPDATE turns SET status = 'interrupted' WHERE status = 'generating'") }
        database = db
        return db
    }
}
