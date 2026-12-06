import Foundation
import SwiftUI
import SwiftData
import PhotosUI
import AudioToolbox
import UIKit

struct PendingRush: Codable, Identifiable {
    var id = UUID()
    let assetID: String?
    let pickOrder: Int
    let timelineOrder: Int
    var lastFraction: Double?

    func destination(extension ext: String) -> URL {
        StorageManager.sourcesDirectory.appendingPathComponent(id.uuidString)
            .appendingPathExtension(ext.isEmpty ? "mov" : ext)
    }

    func stagedSource() throws -> URL? {
        try FileManager.default.contentsOfDirectory(at: StorageManager.sourcesDirectory,
            includingPropertiesForKeys: nil).first { $0.deletingPathExtension().lastPathComponent == id.uuidString }
    }

    func discardStagedSource() {
        if let source = try? stagedSource() { try? FileManager.default.removeItem(at: source) }
    }
}

struct PendingImportBatch: Codable {
    var total = 0
    var entries: [PendingRush] = []

    init(project: ClipProject) throws {
        if let data = project.pendingImportData {
            self = try JSONDecoder().decode(Self.self, from: data)
        }
    }

    func store(in project: ClipProject) throws {
        project.pendingImportData = entries.isEmpty ? nil : try JSONEncoder().encode(self)
    }
}

@MainActor
@Observable
final class ImportController {
    static let shared = ImportController()
    typealias Loader = (PendingRush, PhotosPickerItem?) async throws -> ImportedRushInfo

    struct Status {
        var progress: ImportProgress?
        var startedAt: Date?
        var errors: [String] = []
        var completion = 0
    }

    private var statuses: [PersistentIdentifier: Status] = [:]
    @ObservationIgnored private var tasks: [PersistentIdentifier: Task<Void, Never>] = [:]
    @ObservationIgnored private var providers: [UUID: PhotosPickerItem] = [:]
    private let load: Loader

    init(load: @escaping Loader = PhotoImporter.importSingle) { self.load = load }

    func status(for project: ClipProject) -> Status {
        statuses[project.persistentModelID] ?? Status()
    }

    func start(items: [PhotosPickerItem], project: ClipProject, context: ModelContext) throws {
        guard !items.isEmpty else { return }
        var batch = try PendingImportBatch(project: project)
        var known = Set(batch.entries.compactMap(\.assetID))
        var order = max(project.rushes.map(\.orderIndex).max() ?? -1,
                        batch.entries.map(\.timelineOrder).max() ?? -1) + 1
        var live: [UUID: PhotosPickerItem] = [:]
        for item in items {
            if let id = item.itemIdentifier, !known.insert(id).inserted {
                if let entry = batch.entries.first(where: { $0.assetID == id }) { live[entry.id] = item }
                continue
            }
            let entry = PendingRush(assetID: item.itemIdentifier, pickOrder: batch.total, timelineOrder: order)
            batch.entries.append(entry)
            live[entry.id] = item
            batch.total += 1
            order += 1
        }
        let previous = project.pendingImportData
        try batch.store(in: project)
        do { try context.save() } catch { project.pendingImportData = previous; throw error }
        providers.merge(live) { _, fresh in fresh }
        resume(project, context: context)
    }

    func resumePending(context: ModelContext) {
        let pending = FetchDescriptor<ClipProject>(predicate: #Predicate { $0.pendingImportData != nil })
        guard let projects = try? context.fetch(pending) else { return }
        for project in projects { resume(project, context: context) }
    }

    func resume(_ project: ClipProject, context: ModelContext) {
        let key = project.persistentModelID
        guard !BackgroundWork.shared.suspended, project.pendingImportData != nil, tasks[key] == nil else { return }
        statuses[key, default: Status()].startedAt = .now
        tasks[key] = Task { await run(project, key: key, context: context) }
    }

    /// Enregistre l'abandon avant d'arrêter le transfert en cours.
    func cancel(_ project: ClipProject, context: ModelContext) throws {
        let key = project.persistentModelID
        let entries = try PendingImportBatch(project: project).entries
        let previous = project.pendingImportData
        project.pendingImportData = nil
        do { try context.save() } catch { project.pendingImportData = previous; throw error }
        tasks.removeValue(forKey: key)?.cancel()
        statuses.removeValue(forKey: key)
        for entry in entries {
            providers.removeValue(forKey: entry.id)
            entry.discardStagedSource()
        }
    }

    func waitUntilIdle(_ project: ClipProject) async {
        await tasks[project.persistentModelID]?.value
    }

    private func run(_ project: ClipProject, key: PersistentIdentifier, context: ModelContext) async {
        guard !Task.isCancelled else { return }
        var interrupted = false
        let ticket = BackgroundWork.shared.begin("Import des rushs") {
            interrupted = true
            self.tasks[key]?.cancel()
        }
        defer {
            BackgroundWork.shared.end(ticket)
            if interrupted {
                tasks.removeValue(forKey: key)
                statuses[key, default: Status()].progress = nil
                if !BackgroundWork.shared.suspended { resume(project, context: context) }
            }
        }
        var attempted = Set<UUID>()
        var errors: [String] = []
        do {
            while !Task.isCancelled {
                let batch = try PendingImportBatch(project: project)
                guard let entry = batch.entries.first(where: { !attempted.contains($0.id) }) else { break }
                attempted.insert(entry.id)
                BackgroundWork.shared.update(ticket, Double(batch.total - batch.entries.count) / Double(max(1, batch.total)))
                statuses[key, default: Status()].progress = ImportProgress(
                    completed: batch.total - batch.entries.count, total: batch.total,
                    currentName: "vidéo \(entry.pickOrder + 1)", errors: errors, currentFraction: entry.lastFraction ?? 0)
                let info: ImportedRushInfo
                do {
                    let report: @Sendable (Double) -> Void = { value in
                        Task { @MainActor in
                            guard value.isFinite, project.modelContext != nil, !project.isDeleted, let state = self.statuses[key]?.progress,
                                  state.currentName == "vidéo \(entry.pickOrder + 1)",
                                  var current = try? PendingImportBatch(project: project),
                                  let i = current.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                            let fraction = min(1, max(0, value))
                            self.statuses[key]?.progress?.currentFraction = fraction
                            BackgroundWork.shared.update(ticket, (Double(state.completed) + fraction) / Double(max(1, state.total)))
                            if fraction - (current.entries[i].lastFraction ?? 0) >= 0.1 {
                                current.entries[i].lastFraction = fraction
                                try? current.store(in: project)
                                try? context.save()
                            }
                        }
                    }
                    info = try await PhotoImporter.$reportFraction.withValue(report) {
                        try await load(entry, providers[entry.id])
                    }
                } catch {
                    if Task.isCancelled { if !interrupted { entry.discardStagedSource() }; return }
                    errors.append("Vidéo \(entry.pickOrder + 1) : \(error.localizedDescription)")
                    continue
                }
                if Task.isCancelled { if !interrupted { entry.discardStagedSource() }; return }
                // D'autres sélections peuvent avoir été ajoutées pendant le téléchargement.
                var current = try PendingImportBatch(project: project)
                current.entries.removeAll { $0.id == entry.id }
                let inserted = integrate(info, order: entry.timelineOrder, into: project, context: context)
                try current.store(in: project)
                project.updatedAt = .now
                // Le rush et le retrait de sa tâche sont validés dans la même transaction.
                do { try context.save() } catch { context.rollback(); throw error }
                if !inserted { entry.discardStagedSource() }
                providers.removeValue(forKey: entry.id)
            }
        } catch { errors.append(error.localizedDescription) }
        guard !Task.isCancelled else { return }
        if errors.isEmpty && project.pendingImportData == nil {
            AudioServicesPlaySystemSound(1001)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        statuses[key, default: Status()].progress = nil
        statuses[key, default: Status()].startedAt = nil
        statuses[key, default: Status()].errors = errors
        statuses[key, default: Status()].completion += 1
        tasks.removeValue(forKey: key)
    }

    /// Intègre un rush importé (dédupliqué). Persistance immédiate.
    private func integrate(_ info: ImportedRushInfo, order: Int, into project: ClipProject, context: ModelContext) -> Bool {
        // Doublon : identifiant PhotoKit, ou repli taille+durée+dimensions
        // quand le picker n'a pas fourni d'identifiant.
        // Un rush EN SURSIS ne compte pas comme doublon : le réimporter juste
        // après l'avoir écarté aurait été refusé en silence, puis le sursis
        // l'aurait effacé — l'import aurait fait disparaître le rush.
        let isDuplicate = project.visibleRushes.contains { existing in
            if let id = info.assetIdentifier, let existingID = existing.assetIdentifier {
                return id == existingID
            }
            return existing.fileSizeBytes == info.fileSizeBytes
                && existing.fileSizeBytes > 0
                && existing.durationValue == info.duration.value
                && existing.durationTimescale == info.duration.timescale
                && existing.width == info.width
                && existing.height == info.height
        }
        if isDuplicate { return false }

        let rush = Rush()
        rush.orderIndex = order
        rush.assetIdentifier = info.assetIdentifier
        rush.originalFilename = info.originalFilename
        rush.captureDate = info.captureDate
        rush.fileCreationDate = info.fileCreationDate
        rush.pickOrder = info.pickOrder
        rush.durationValue = info.duration.value
        rush.durationTimescale = info.duration.timescale
        rush.width = info.width
        rush.height = info.height
        rush.nominalFrameRate = info.nominalFrameRate
        rush.codec = info.codec
        rush.rotationDegrees = info.rotationDegrees
        rush.colorimetry = info.colorimetry
        rush.is10Bit = info.is10Bit
        rush.fileSizeBytes = info.fileSizeBytes
        rush.localSourceRelativePath = info.localRelativePath
        rush.availability = .offlineReady
        rush.project = project
        context.insert(rush)
        return true
    }
}
