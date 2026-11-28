import Foundation
import SQLite3
import CryptoKit

enum OfflineStoreError: LocalizedError {
    case invalidScope, database, unsupportedSchema, invalidFile
    var errorDescription: String? {
        switch self {
        case .invalidScope: return "Invalid offline workspace."
        case .database: return "Unable to save local data."
        case .unsupportedSchema: return "Local data requires a newer app version."
        case .invalidFile: return "Unable to save this attachment."
        }
    }
}

struct OfflineScope {
    let origin: URL
    let userID: String
    let organizationID: String

    func directory(in root: URL) throws -> URL {
        guard let user = UUID(uuidString: userID), let org = UUID(uuidString: organizationID),
              let scheme = origin.scheme, let host = origin.host else { throw OfflineStoreError.invalidScope }
        let identity = "\(scheme.lowercased())://\(host.lowercased()):\(origin.port ?? (scheme == "https" ? 443 : 80))|\(user.uuidString)|\(org.uuidString)"
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(digest, isDirectory: true)
    }
}

struct OfflineMutation: Codable, Identifiable {
    let id: UUID
    let entityID: UUID
    let inspectionID: UUID
    let baseVersion: Int64?
    let payload: Data
    let createdAt: Date
    var retries: Int = 0
    var nextAttempt: Date = .distantPast
    var state: String = "queued"
    var lastError: String?
}

struct OfflineChange {
    let entity: String
    let id: String
    let version: Int64
    let deleted: Bool
    let payload: Data
}

struct OfflineMedia: Codable, Identifiable {
    let id: UUID
    let inspectionID: UUID
    let mime: String
    let size: Int64
    let relativePath: String
    let capturedAt: Date
    let checksum: String
    var state: String = "queued"
    var backendID: String?
}

// One connection owned by an actor; no credentials or signed URLs in the database.
actor OfflineStore {
    private var db: OpaquePointer?
    private let directory: URL
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(root: URL, scope: OfflineScope) throws {
        let directory = try scope.directory(in: root)
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var excluded = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        var connection: OpaquePointer?
        guard sqlite3_open_v2(directory.appendingPathComponent("offline.sqlite").path, &connection,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
            let connection else {
            if let connection { sqlite3_close(connection) }
            throw OfflineStoreError.database
        }
        do {
            sqlite3_busy_timeout(connection, 5000)
            try Self.exec(connection, "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;")
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK else {
                throw OfflineStoreError.database
            }
            let version: Int32
            if sqlite3_step(statement) == SQLITE_ROW { version = sqlite3_column_int(statement, 0) }
            else { sqlite3_finalize(statement); throw OfflineStoreError.database }
            sqlite3_finalize(statement)
            guard version <= 1 else { throw OfflineStoreError.unsupportedSchema }
            if version == 0 {
                try Self.exec(connection, """
                    BEGIN IMMEDIATE;
                    CREATE TABLE snapshots (key TEXT PRIMARY KEY, payload BLOB NOT NULL);
                    CREATE TABLE entities (kind TEXT NOT NULL, id TEXT NOT NULL, version INTEGER NOT NULL,
                        deleted INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(kind,id));
                    CREATE TABLE cursors (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                    CREATE TABLE mutations (sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL,
                        payload BLOB NOT NULL);
                    CREATE TABLE media (id TEXT PRIMARY KEY, payload BLOB NOT NULL);
                    PRAGMA user_version=1;
                    COMMIT;
                    """)
            }
            db = connection
        } catch {
            sqlite3_close(connection)
            throw error
        }
    }

    deinit { if let db { sqlite3_close(db) } }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw OfflineStoreError.database }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw OfflineStoreError.database
        }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private func bind(_ value: String, _ index: Int32, _ stmt: OpaquePointer) throws {
        guard sqlite3_bind_text(stmt, index, value, -1, Self.transient) == SQLITE_OK else {
            throw OfflineStoreError.database
        }
    }

    private func bind(_ value: Data, _ index: Int32, _ stmt: OpaquePointer) throws {
        let rc = value.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), Self.transient)
        }
        guard rc == SQLITE_OK else { throw OfflineStoreError.database }
    }

    private func finish(_ stmt: OpaquePointer) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw OfflineStoreError.database }
    }

    private func blob(_ stmt: OpaquePointer, _ index: Int32) -> Data {
        guard let ptr = sqlite3_column_blob(stmt, index) else { return Data() }
        return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, index)))
    }

    private func transaction(_ work: () throws -> Void) throws {
        guard let db else { throw OfflineStoreError.database }
        try Self.exec(db, "BEGIN IMMEDIATE")
        do {
            try work()
            try Self.exec(db, "COMMIT")
        } catch {
            try? Self.exec(db, "ROLLBACK")
            throw error
        }
    }

    func saveSnapshot<T: Encodable>(_ value: T, key: String) throws {
        let data = try JSONEncoder().encode(value)
        try statement("INSERT INTO snapshots VALUES (?,?) ON CONFLICT(key) DO UPDATE SET payload=excluded.payload") {
            try bind(key, 1, $0); try bind(data, 2, $0); try finish($0)
        }
    }

    func snapshot<T: Decodable>(_ type: T.Type, key: String) throws -> T? {
        try statement("SELECT payload FROM snapshots WHERE key=?") {
            try bind(key, 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return try JSONDecoder().decode(type, from: blob($0, 0))
            case SQLITE_DONE: return nil
            default: throw OfflineStoreError.database
            }
        }
    }

    func apply(_ changes: [OfflineChange], cursor: String) throws {
        try transaction {
            for change in changes {
                try statement("""
                    INSERT INTO entities VALUES (?,?,?,?,?)
                    ON CONFLICT(kind,id) DO UPDATE SET version=excluded.version,deleted=excluded.deleted,payload=excluded.payload
                    WHERE excluded.version > entities.version AND entities.deleted=0
                    """) {
                    try bind(change.entity, 1, $0); try bind(change.id, 2, $0)
                    guard sqlite3_bind_int64($0, 3, change.version) == SQLITE_OK,
                          sqlite3_bind_int($0, 4, change.deleted ? 1 : 0) == SQLITE_OK else {
                        throw OfflineStoreError.database
                    }
                    try bind(change.payload, 5, $0); try finish($0)
                }
            }
            try statement("INSERT INTO cursors VALUES ('pull',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value") {
                try bind(cursor, 1, $0); try finish($0)
            }
        }
    }

    func cursor() throws -> String? {
        try statement("SELECT value FROM cursors WHERE key='pull'") {
            switch sqlite3_step($0) {
            case SQLITE_ROW:
                guard let value = sqlite3_column_text($0, 0) else { throw OfflineStoreError.database }
                return String(cString: value)
            case SQLITE_DONE: return nil
            default: throw OfflineStoreError.database
            }
        }
    }

    func entity(kind: String, id: String) throws -> Data? {
        try statement("SELECT payload FROM entities WHERE kind=? AND id=? AND deleted=0") {
            try bind(kind, 1, $0); try bind(id, 2, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return blob($0, 0)
            case SQLITE_DONE: return nil
            default: throw OfflineStoreError.database
            }
        }
    }

    func enqueue(_ operation: OfflineMutation) throws {
        let data = try JSONEncoder().encode(operation)
        try statement("INSERT INTO mutations(id,payload) VALUES (?,?)") {
            try bind(operation.id.uuidString, 1, $0); try bind(data, 2, $0); try finish($0)
        }
    }

    func mutations() throws -> [OfflineMutation] {
        try statement("SELECT payload FROM mutations ORDER BY sequence") { stmt in
            var result: [OfflineMutation] = []
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: result.append(try JSONDecoder().decode(OfflineMutation.self, from: blob(stmt, 0)))
                case SQLITE_DONE: return result
                default: throw OfflineStoreError.database
                }
            }
        }
    }

    func saveMedia(source: URL, inspectionID: UUID, mime: String) throws -> OfflineMedia {
        guard ["image/jpeg", "image/png", "image/heic", "audio/mp4", "audio/mpeg"].contains(mime) else {
            throw OfflineStoreError.invalidFile
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: source.path)
        guard let size = attrs[.size] as? NSNumber, size.int64Value > 0,
              size.int64Value <= 50 * 1024 * 1024 else { throw OfflineStoreError.invalidFile }
        let id = UUID()
        let relative = id.uuidString + ".media"
        let destination = directory.appendingPathComponent(relative)
        // Atomic write before queue insert. On insert failure keep the file for recovery.
        let bytes = try Data(contentsOf: source)
        try bytes.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let checksum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let media = OfflineMedia(id: id, inspectionID: inspectionID, mime: mime, size: Int64(bytes.count),
            relativePath: relative, capturedAt: Date(), checksum: checksum)
        let encoded = try JSONEncoder().encode(media)
        try statement("INSERT INTO media VALUES (?,?)") {
            try bind(id.uuidString, 1, $0); try bind(encoded, 2, $0); try finish($0)
        }
        return media
    }

    func media() throws -> [OfflineMedia] {
        try statement("SELECT payload FROM media ORDER BY rowid") { stmt in
            var result: [OfflineMedia] = []
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: result.append(try JSONDecoder().decode(OfflineMedia.self, from: blob(stmt, 0)))
                case SQLITE_DONE: return result
                default: throw OfflineStoreError.database
                }
            }
        }
    }

    func file(for media: OfflineMedia) -> URL {
        directory.appendingPathComponent(media.id.uuidString + ".media")
    }
}
