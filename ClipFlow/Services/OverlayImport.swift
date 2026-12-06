import Photos
import SwiftUI
import PhotosUI
import SwiftData
import UIKit

@MainActor
final class OverlayImport {
    static let shared = OverlayImport()

    struct Request: Codable {
        let id: UUID
        let photo: String?
        let ratio: Double
        var file: URL { StorageManager.applicationSupportDirectory.appendingPathComponent("overlay-input-\(id).data") }
    }

    private var workers: [UUID: Task<OverlayLayer, Error>] = [:]

    func restore(_ context: ModelContext) {
        let pending = FetchDescriptor<ClipProject>(predicate: #Predicate { $0.pendingOverlay != nil })
        for project in (try? context.fetch(pending)) ?? [] {
            Task { _ = try? await run(project: project, item: nil, context: context) }
        }
    }

    func add(_ item: PhotosPickerItem, ratio: Double, project: ClipProject, context: ModelContext) async throws -> OverlayLayer {
        guard project.pendingOverlay == nil else { throw CocoaError(.fileWriteFileExists) }
        let request = Request(id: UUID(), photo: item.itemIdentifier, ratio: ratio)
        project.pendingOverlay = try JSONEncoder().encode(request)
        try context.save()
        return try await run(project: project, item: item, context: context)
    }

    func cancel(_ project: ClipProject, context: ModelContext) throws {
        guard let data = project.pendingOverlay else { return }
        let request = try JSONDecoder().decode(Request.self, from: data)
        project.pendingOverlay = nil
        try context.save()
        workers[request.id]?.cancel()
        try? FileManager.default.removeItem(at: request.file)
    }

    func run(project: ClipProject, item: PhotosPickerItem?, context: ModelContext) async throws -> OverlayLayer {
        guard let data = project.pendingOverlay, !BackgroundWork.shared.suspended else { throw CancellationError() }
        let request = try JSONDecoder().decode(Request.self, from: data)
        if let worker = workers[request.id] { return try await worker.value }
        let job = Task { () throws -> OverlayLayer in
            let ticket = BackgroundWork.shared.begin("Import de l’incrustation") { self.workers[request.id]?.cancel() }
            defer { workers[request.id] = nil; BackgroundWork.shared.end(ticket) }
            if !FileManager.default.fileExists(atPath: request.file.path) {
                if let item {
                    guard let bytes = try await item.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadCorruptFile) }
                    try Task.checkCancellation()
                    try bytes.write(to: request.file, options: .atomic)
                } else {
                    guard let photo = request.photo,
                          let asset = PHAsset.fetchAssets(withLocalIdentifiers: [photo], options: nil).firstObject else {
                        throw CocoaError(.fileReadNoPermission)
                    }
                    let entries = PHAssetResource.assetResources(for: asset)
                    guard let resource = entries.first(where: { $0.type == .fullSizePhoto }) ?? entries.first(where: { $0.type == .photo }) else {
                        throw CocoaError(.fileNoSuchFile)
                    }
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    let options = PHAssetResourceRequestOptions()
                    options.isNetworkAccessAllowed = true
                    options.progressHandler = { value in Task { @MainActor in BackgroundWork.shared.update(ticket, value) } }
                    try await PhotoResourceTransfer().write(resource, to: temp, options: options)
                    try Task.checkCancellation()
                    try FileManager.default.moveItem(at: temp, to: request.file)
                }
                StorageManager.excludeFromBackup(request.file)
            }
            try Task.checkCancellation()
            guard project.modelContext != nil, !project.isDeleted, project.pendingOverlay == data else { throw CancellationError() }
            guard let image = UIImage(contentsOfFile: request.file.path) else { throw CocoaError(.fileReadCorruptFile) }
            let layer = OverlayLayer()
            layer.kind = .image
            layer.imageFilename = try OverlayStore.saveImage(image)
            layer.relativeWidth = 0.22
            layer.anchorIndex = 8
            layer.imageAspect = Double(image.size.height / max(image.size.width, 1))
            if let center = OverlayLayer.anchoredCenter(anchorIndex: 8, relativeSpan: OverlayGeometry.span(of: layer),
                    relativeHeight: OverlayGeometry.height(of: layer, videoRatio: request.ratio)) {
                layer.centerX = center.x
                layer.centerY = center.y
                layer.anchorVideoRatio = request.ratio
            }
            layer.stackOrder = (project.overlays.map(\.stackOrder).max() ?? -1) + 1
            context.insert(layer)
            layer.project = project
            project.pendingOverlay = nil
            do { try context.save() } catch {
                context.delete(layer)
                project.pendingOverlay = data
                throw error
            }
            try? FileManager.default.removeItem(at: request.file)
            return layer
        }
        workers[request.id] = job
        return try await job.value
    }
}
