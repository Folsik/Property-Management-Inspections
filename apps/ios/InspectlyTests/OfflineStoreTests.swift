import XCTest
@testable import Inspectly

final class OfflineStoreTests: XCTestCase {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }
    private func scope(user: String = UUID().uuidString, org: String = UUID().uuidString) -> OfflineScope {
        OfflineScope(origin: URL(string: "https://staging.inspectly.app")!, userID: user, organizationID: org)
    }

    func testPersistenceAndOrdering() async throws {
        let path = root()
        defer { try? FileManager.default.removeItem(at: path) }
        let tenant = scope()
        let first = OfflineMutation(id: UUID(), entityID: UUID(), inspectionID: UUID(), baseVersion: nil,
            payload: Data("first".utf8), createdAt: Date())
        let second = OfflineMutation(id: UUID(), entityID: first.entityID, inspectionID: first.inspectionID,
            baseVersion: 1, payload: Data("second".utf8), createdAt: Date())
        let db = try OfflineStore(root: path, scope: tenant)
        try await db.enqueue(first)
        try await db.enqueue(second)
        try await db.saveSnapshot(["inspection"], key: "test")
        let reopened = try OfflineStore(root: path, scope: tenant)
        let ids = try await reopened.mutations().map(\.id)
        XCTAssertEqual(ids, [first.id, second.id])
        let snapshot = try await reopened.snapshot([String].self, key: "test")
        XCTAssertEqual(snapshot, ["inspection"])
        let other = try OfflineStore(root: path, scope: scope(org: tenant.organizationID))
        let otherQueue = try await other.mutations()
        XCTAssertTrue(otherQueue.isEmpty)
    }

    func testCursorAndTombstone() async throws {
        let path = root()
        defer { try? FileManager.default.removeItem(at: path) }
        let tenant = scope()
        let db = try OfflineStore(root: path, scope: tenant)
        let id = UUID().uuidString
        let data = Data("item".utf8)
        try await db.apply([OfflineChange(entity: "inspection_item", id: id, version: 1, deleted: false, payload: data)], cursor: "one")
        try await db.apply([OfflineChange(entity: "inspection_item", id: id, version: 2, deleted: true, payload: data)], cursor: "two")
        try await db.apply([OfflineChange(entity: "inspection_item", id: id, version: 1, deleted: false, payload: data)], cursor: "three")
        let reopened = try OfflineStore(root: path, scope: tenant)
        let cursor = try await reopened.cursor()
        let entity = try await reopened.entity(kind: "inspection_item", id: id)
        XCTAssertEqual(cursor, "three")
        XCTAssertNil(entity)
    }

    func testMediaSurvivesReopen() async throws {
        let path = root()
        defer { try? FileManager.default.removeItem(at: path) }
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let source = path.appendingPathComponent("source")
        let data = Data("test bytes".utf8)
        try data.write(to: source)
        let tenant = scope()
        let db = try OfflineStore(root: path, scope: tenant)
        let saved = try await db.saveMedia(source: source, inspectionID: UUID(), mime: "image/jpeg")
        try FileManager.default.removeItem(at: source)
        let reopened = try OfflineStore(root: path, scope: tenant)
        let records = try await reopened.media()
        XCTAssertEqual(records.first?.id, saved.id)
        let file = await reopened.file(for: saved)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
