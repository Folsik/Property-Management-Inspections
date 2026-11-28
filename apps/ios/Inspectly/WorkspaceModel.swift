import Foundation
import Combine

@MainActor
final class WorkspaceModel: ObservableObject {
    let organization: Organization
    private let api: APIClient
    private let userID: String
    private var localStore: OfflineStore?
    @Published private(set) var showingCachedData = false

    @Published private(set) var properties: [PropertyRecord] = []
    @Published private(set) var inspections: [InspectionRecord] = []
    @Published private(set) var items: [InspectionItemRecord] = []
    @Published private(set) var media: [InspectionMedia] = []
    @Published private(set) var isLoading = false
    @Published private(set) var message: String?
    @Published private(set) var hasLoaded = false

    init(organization: Organization, api: APIClient, userID: String) {
        self.organization = organization
        self.api = api
        self.userID = userID
    }

    private func store() async throws -> OfflineStore {
        if let localStore { return localStore }
        let origin = try await api.offlineOrigin()
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("InspectlyOffline", isDirectory: true)
        let opened = try OfflineStore(root: root, scope: OfflineScope(origin: origin, userID: userID, organizationID: organization.id))
        localStore = opened
        return opened
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            async let properties = api.properties(in: organization.id)
            async let inspections = api.inspections(in: organization.id)
            let (newProperties, newInspections) = try await (properties, inspections)
            let cache = try await store()
            try await cache.saveSnapshot(newProperties, key: "properties")
            try await cache.saveSnapshot(newInspections, key: "inspections")
            showingCachedData = false
            self.properties = newProperties
            self.inspections = newInspections
            message = nil
            hasLoaded = true
        } catch let error as URLError {
            do {
                let cache = try await store()
                properties = try await cache.snapshot([PropertyRecord].self, key: "properties") ?? []
                inspections = try await cache.snapshot([InspectionRecord].self, key: "inspections") ?? []
                showingCachedData = true
                hasLoaded = true
                message = "Offline — showing previously saved data."
            } catch { message = error.localizedDescription }
            _ = error
        } catch {
            message = error.localizedDescription
        }
    }

    func loadItems(inspectionID: String) async {
        items = []
        do {
            let loaded = try await api.items(in: organization.id, inspectionID: inspectionID)
            let cache = try await store()
            try await cache.saveSnapshot(loaded, key: "items-" + inspectionID)
            items = loaded
            message = nil
        } catch is URLError {
            do {
                let cache = try await store()
                items = try await cache.snapshot([InspectionItemRecord].self, key: "items-" + inspectionID) ?? []
                message = "Offline — showing previously saved items."
            } catch { message = error.localizedDescription }
        } catch {
            message = error.localizedDescription
        }
    }

    func createProperty(name: String, street: String, city: String) async -> Bool {
        do {
            try await api.createProperty(in: organization.id, named: name, street: street, city: city)
            await load()
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func createInspection(propertyID: String, type: String) async -> Bool {
        do {
            try await api.createInspection(in: organization.id, propertyID: propertyID, type: type)
            await load()
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func addItem(inspectionID: String, title: String, notes: String, severity: String, clientID: UUID) async -> Bool {
        do {
            try await api.createItem(in: organization.id, inspectionID: inspectionID, title: title, notes: notes,
                                     severity: severity, clientID: clientID)
            await loadItems(inspectionID: inspectionID)
            await load()
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func setItemStatus(inspectionID: String, item: InspectionItemRecord, status: String) async -> Bool {
        do {
            try await api.updateItem(in: organization.id, inspectionID: inspectionID, itemID: item.id,
                                     version: item.version, status: status)
            await loadItems(inspectionID: inspectionID)
            await load()
            return true
        } catch {
            // Preserve the original server version. A 409 must never silently overwrite.
            message = error.localizedDescription + " Refresh and review any changes made by another inspector."
            await loadItems(inspectionID: inspectionID)
            return false
        }
    }

    func loadMedia(inspectionID: String) async {
        do {
            media = try await api.media(in: organization.id, inspectionID: inspectionID)
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    func uploadMedia(inspectionID: String, file: URL, mime: String) async -> Bool {
        do {
            try await api.uploadMedia(in: organization.id, inspectionID: inspectionID, file: file, mime: mime)
            await loadMedia(inspectionID: inspectionID)
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func transcribe(inspectionID: String, mediaID: String) async -> Bool {
        do {
            try await api.requestTranscription(in: organization.id, inspectionID: inspectionID, mediaID: mediaID)
            message = nil
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func report(inspectionID: String, mediaID: String) async throws -> Data {
        try await api.generatedReport(in: organization.id, inspectionID: inspectionID, mediaID: mediaID)
    }

    func clearMessage() { message = nil }
}
