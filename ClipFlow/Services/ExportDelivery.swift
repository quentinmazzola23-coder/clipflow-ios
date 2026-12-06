import Foundation
import Photos

/// One directory per explicit export. A completed movie and its Photos receipt
/// survive process termination and are outside the temporary render directory.
struct ExportDelivery {
    let id: UUID
    private var directory: URL {
        StorageManager.applicationSupportDirectory.appendingPathComponent("Deliveries").appendingPathComponent(id.uuidString)
    }
    private var ready: URL { directory.appendingPathComponent("Ready") }
    private var receipt: URL { directory.appendingPathComponent("asset-id") }
    var hasReceipt: Bool { FileManager.default.fileExists(atPath: receipt.path) }
    func staged() throws -> URL? {
        guard FileManager.default.fileExists(atPath: ready.path) else { return nil }
        return try FileManager.default.contentsOfDirectory(at: ready, includingPropertiesForKeys: nil).first
    }
    func stage(_ url: URL) throws {
        if try staged() != nil { return }
        try FileManager.default.createDirectory(at: ready, withIntermediateDirectories: true)
        StorageManager.excludeFromBackup(directory)
        try FileManager.default.moveItem(at: url, to: ready.appendingPathComponent(url.lastPathComponent))
    }
    func publish(album: String?) async throws -> String {
        try await PhotoExportService.ensureAuthorization()
        return try await publishStaged(
            assetExists: { PHAsset.fetchAssets(withLocalIdentifiers: [$0], options: nil).firstObject != nil },
            create: { file, record in
                try await PhotoExportService.saveToPhotos(fileURL: file, projectName: album, record: record,
                    onRejected: { try? FileManager.default.removeItem(at: receipt) })
            })
    }

    func publishStaged(assetExists: (String) -> Bool,
                       create: (URL, @escaping (String) throws -> Void) async throws -> String?) async throws -> String {
        if hasReceipt {
            let identifier = try String(contentsOf: receipt, encoding: .utf8)
            guard assetExists(identifier) else {
                throw PhotoExportError.saveFailed("Enregistrement précédent à vérifier dans Photos avant toute nouvelle copie.")
            }
            return identifier
        }
        guard let file = try staged() else { throw PhotoExportError.saveFailed("Rendu intermédiaire absent.") }
        guard let identifier = try await create(file, { try $0.write(to: receipt, atomically: true, encoding: .utf8) }) else {
            throw PhotoExportError.saveFailed("Identifiant Photos absent.")
        }
        return identifier
    }
    func discard() { try? FileManager.default.removeItem(at: directory) }
}
