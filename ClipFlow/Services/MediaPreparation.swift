import AVFoundation
import SwiftData

@MainActor
final class MediaPreparation {
    static let shared = MediaPreparation()
    private var ranges: [PersistentIdentifier: Task<Bool, Never>] = [:]
    private var motions: [PersistentIdentifier: Task<[MotionPeak], Error>] = [:]

    func restore(_ context: ModelContext) {
        let pending = FetchDescriptor<Passage>(predicate: #Predicate { $0.needsRangePreparation == true })
        let motion = FetchDescriptor<Rush>(predicate: #Predicate { $0.pendingMotionSpacing != nil })
        let passages = (try? context.fetch(pending)) ?? []
        let rushes = (try? context.fetch(motion)) ?? []
        guard !passages.isEmpty || !rushes.isEmpty else { return }
        Task {
            for passage in passages {
                guard !BackgroundWork.shared.suspended else { return }
                if passage.needsRangePreparation, let rush = passage.rush {
                    _ = await range(passage, rush: rush, context: context)
                }
            }
            for rush in rushes {
                guard !BackgroundWork.shared.suspended else { return }
                if let spacing = rush.pendingMotionSpacing {
                    _ = try? await peaks(rush, spacing: spacing, context: context)
                }
            }
        }
    }

    func range(_ passage: Passage, rush: Rush, context: ModelContext) async -> Bool {
        guard !passage.isDeleted, let path = rush.localSourceRelativePath else { return false }
        let id = passage.persistentModelID
        if let running = ranges[id] {
            let ready = await running.value
            if !ready && !BackgroundWork.shared.suspended && !Task.isCancelled,
               !passage.isDeleted && passage.needsRangePreparation && ranges[id] == nil {
                return await range(passage, rush: rush, context: context)
            }
            return ready
        }
        let selected = passage.sourceRange
        passage.needsRangePreparation = true
        do { try context.save() } catch { return false }
        let margin = MediaAvailabilityService.cacheMargin(for: rush)
        let start = CMTimeMaximum(.zero, CMTimeSubtract(selected.start, margin))
        let end = CMTimeMinimum(rush.duration, CMTimeAdd(selected.end, margin))
        let job = Task {
            let ticket = BackgroundWork.shared.begin("Préparation du clip") { self.ranges[id]?.cancel() }
            defer { ranges[id] = nil; BackgroundWork.shared.end(ticket) }
            let name = "range-\(UUID().uuidString).mov"
            let destination = StorageManager.url(forCachedRangeRelativePath: name)
            guard let actual = await ProjectEditorView.remuxRange(source: StorageManager.url(forSourceRelativePath: path),
                      destination: destination, start: start, end: end),
                  !Task.isCancelled, !passage.isDeleted, passage.modelContext != nil,
                  passage.sourceRange == selected, actual <= selected.start else {
                try? FileManager.default.removeItem(at: destination)
                return false
            }
            let previous = passage.cachedRangeRelativePath
            let previousOffset = (passage.cachedRangeOffsetValue, passage.cachedRangeOffsetTimescale)
            StorageManager.excludeFromBackup(destination)
            passage.cachedRangeRelativePath = name
            passage.cachedRangeOffsetValue = actual.value
            passage.cachedRangeOffsetTimescale = actual.timescale
            passage.needsRangePreparation = false
            do { try context.save() } catch {
                passage.cachedRangeRelativePath = previous
                (passage.cachedRangeOffsetValue, passage.cachedRangeOffsetTimescale) = previousOffset
                passage.needsRangePreparation = true
                try? FileManager.default.removeItem(at: destination)
                return false
            }
            if let previous { try? FileManager.default.removeItem(at: StorageManager.url(forCachedRangeRelativePath: previous)) }
            return true
        }
        ranges[id] = job
        return await job.value
    }

    func peaks(_ rush: Rush, spacing: Double, context: ModelContext) async throws -> [MotionPeak] {
        let id = rush.persistentModelID
        guard let path = rush.localSourceRelativePath else { throw CocoaError(.fileNoSuchFile) }
        if let running = motions[id] { return try await running.value }
        rush.pendingMotionSpacing = spacing
        try context.save()
        let url = StorageManager.url(forSourceRelativePath: path)
        let job = Task { () throws -> [MotionPeak] in
            let ticket = BackgroundWork.shared.begin("Analyse du mouvement") { self.motions[id]?.cancel() }
            defer { motions[id] = nil; BackgroundWork.shared.end(ticket) }
            let compute = Task.detached(priority: .utility) {
                try await MotionAnalyzer.peaks(from: MotionAnalyzer.samples(for: url), minimumSpacing: spacing)
            }
            let result = try await withTaskCancellationHandler { try await compute.value } onCancel: { compute.cancel() }
            try Task.checkCancellation()
            guard !rush.isDeleted, rush.modelContext != nil, rush.pendingMotionSpacing == spacing else { throw CancellationError() }
            MotionPeakStore.save(result, key: path, spacing: spacing)
            rush.pendingMotionSpacing = nil
            try context.save()
            return result
        }
        motions[id] = job
        return try await job.value
    }

    func clearMotion(_ rush: Rush) {
        rush.pendingMotionSpacing = nil
        motions[rush.persistentModelID]?.cancel()
        MotionPeakStore.clear(key: rush.localSourceRelativePath ?? rush.originalFilename)
    }
}
