import Testing
import SwiftUI
import CoreMedia
import PhotosUI
import SwiftData
@testable import ClipFlow

@MainActor
struct WorkRecoveryTests {
    @Test func normalizedTouchCountsRequireBothSwitchesAndResetErasesFile() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: file) }
        let stats = UsageStatistics(defaults: defaults, file: file)
        let rect = CGRect(x: 100, y: 80, width: 400, height: 600)
        let point = CGPoint(x: 310, y: 390)
        defaults.set(true, forKey: "usageEnabled")
        stats.touch(.editor, point: point, in: rect)
        stats.command(.editor, .validate)
        #expect(stats.totals.isEmpty)
        defaults.set(true, forKey: "devStatsEnabled")
        stats.touch(.editor, point: point, in: rect)
        stats.touch(.editor, point: .zero, in: rect)
        stats.command(.editor, .validate)
        stats.save()
        let reloaded = UsageStatistics(defaults: defaults, file: file)
        let totals = try #require(reloaded.totals[UsageScreen.editor.rawValue])
        #expect(totals.cells[6 * 8 + 4] == 1)
        #expect(totals.cells.reduce(0,+) == 1)
        #expect(totals.commands == [UsageCommand.validate.rawValue: 1])
        reloaded.reset()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func orderedPickerCommitsOnlyFinalSelectionIncludingReselect() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let store = try ModelContainer(for: ClipProject.self, Rush.self, Passage.self, MusicTrack.self, OverlayLayer.self, configurations: config)
        let project = ClipProject(name: "Ordre")
        let context = store.mainContext
        context.insert(project)
        try context.save()
        var ids = ["A","B","C"]
        ids.remove(at: 1)
        ids.append("B")
        let controller = ImportController()
        try controller.start(items: ids.map { PhotosPickerItem(itemIdentifier: $0) }, project: project, context: context)
        let saved = try PendingImportBatch(project: project)
        #expect(saved.entries.map(\.assetID) == ["A","C","B"].map(Optional.some))
        #expect(saved.entries.map(\.timelineOrder) == [0,1,2])
        try controller.start(items: ["A", "B", "D"].map { PhotosPickerItem(itemIdentifier: $0) }, project: project, context: context)
        let reopened = ModelContext(store)
        let storedProject = try #require(reopened.fetch(FetchDescriptor<ClipProject>()).first)
        let appended = try PendingImportBatch(project: storedProject)
        #expect(appended.entries.compactMap(\.assetID) == ["A", "C", "B", "D"])
        #expect(appended.entries.map(\.timelineOrder) == [0, 1, 2, 3])
        try controller.cancel(project, context: context)
    }

    @Test func build124ImportCanResumeWithoutAStoredFraction() throws {
        let project = ClipProject(name: "Migration")
        let bytes = #"{"total":1,"entries":[{"id":"197D76E1-5F10-4F39-BE6D-F558C18F2373","assetID":"rush","pickOrder":0,"timelineOrder":9}]}"#
        project.pendingImportData = Data(bytes.utf8)
        let saved = try PendingImportBatch(project: project)
        let first = try #require(saved.entries.first)
        #expect(first.assetID == "rush")
        #expect(first.timelineOrder == 9)
        #expect(first.lastFraction == nil)
    }

    @Test func exportRecipePreservesExactTimesAndReadyFileAcrossReopen() throws {
        let time = CMTime(value: 1001, timescale: 30000)
        let plan = MontagePlan(placements: [], skippedClipIDs: [7], totalDuration: time, musicStart: .zero)
        let bytes = try JSONEncoder().encode(plan)
        let decoded = try JSONDecoder().decode(MontagePlan.self, from: bytes)
        #expect(decoded.totalDuration.value == 1001 && decoded.totalDuration.timescale == 30000)
        let id = UUID()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).mov")
        try Data([1,2,3]).write(to: source)
        let delivery = ExportDelivery(id: id)
        defer { delivery.discard(); try? FileManager.default.removeItem(at: source) }
        try delivery.stage(source)
        let staged = try #require(try ExportDelivery(id: id).staged())
        #expect(try Data(contentsOf: staged) == Data([1,2,3]))
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test func photosReceiptSurvivesInterruptionAndPreventsSecondWrite() async throws {
        let delivery = ExportDelivery(id: UUID())
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { delivery.discard(); try? FileManager.default.removeItem(at: source) }
        try Data([42]).write(to: source)
        try delivery.stage(source)
        var creates = 0
        do {
            _ = try await delivery.publishStaged(assetExists: { _ in false }) { _, record in
                creates += 1
                try record("synthetic-asset")
                throw CancellationError()
            }
            Issue.record("Une interruption est attendue")
        } catch is CancellationError {}
        let restored = ExportDelivery(id: delivery.id)
        do {
            _ = try await restored.publishStaged(assetExists: { _ in false }) { _, _ in creates += 1; return nil }
            Issue.record("Un reçu non vérifiable doit suspendre la publication")
        } catch PhotoExportError.saveFailed(_) {}
        let identifier = try await restored.publishStaged(assetExists: { $0 == "synthetic-asset" }) { _, _ in
            creates += 1
            return nil
        }
        #expect(identifier == "synthetic-asset")
        #expect(creates == 1)
    }
}
