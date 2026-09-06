import Testing
import SwiftData
import AVFoundation
@testable import ClipFlow

@MainActor
struct ClipDurationTests {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: ClipProject.self, Rush.self, Passage.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    @Test func individualChoiceSurvivesFreshContextAndDoesNotChangeSibling() throws {
        let store = try container()
        let context = store.mainContext
        let project = ClipProject(name: "Durées")
        context.insert(project)
        let chosen = Passage()
        chosen.project = project
        chosen.validationIndex = 0
        chosen.durationChoice = .beats(halfUnits: 6)
        let sibling = Passage()
        sibling.project = project
        sibling.validationIndex = 1
        context.insert(chosen)
        context.insert(sibling)
        try context.save()

        let reloaded = try ModelContext(store).fetch(FetchDescriptor<Passage>()).sorted { $0.validationIndex < $1.validationIndex }
        #expect(reloaded.count == 2)
        #expect(reloaded[0].durationChoice == .beats(halfUnits: 6))
        #expect(reloaded[1].durationChoice == .automatic)
        #expect(project.finalDurationCentiseconds == 130)
    }

    @Test func exactEditChangesActualSourceSelectionAndInvalidatesExport() async throws {
        let store = try container()
        let filename = "duration-test-\(UUID().uuidString).mov"
        let url = StorageManager.url(forCachedRangeRelativePath: filename)
        let generated = try await SyntheticVideoFactory.makeClip(fps: 60, frames: 120)
        try FileManager.default.moveItem(at: generated, to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let passage = Passage()
        passage.cachedRangeRelativePath = filename
        passage.speedNumerator = 1
        passage.speedDenominator = 2
        passage.sourceDurationValue = 65
        passage.sourceDurationTimescale = 100
        passage.exportState = .exported
        store.mainContext.insert(passage)
        try store.mainContext.save()
        try await ClipDurationEditor.apply(.exact(centiseconds: 250), to: passage,
                                           map: nil, musicStart: nil, in: store.mainContext)
        #expect(passage.durationChoice == .exact(centiseconds: 250))
        #expect(passage.sourceDuration.seconds == 1.25)
        #expect(passage.exportState == .notExported)
        #expect(passage.cachedRangeRelativePath == filename)
    }

    @Test func unavailableLongerEditKeepsPreviousSelection() async throws {
        let store = try container()
        let passage = Passage()
        passage.sourceDurationValue = 65
        passage.sourceDurationTimescale = 100
        store.mainContext.insert(passage)
        try store.mainContext.save()
        do {
            try await ClipDurationEditor.apply(.exact(centiseconds: 300), to: passage,
                                               map: nil, musicStart: nil, in: store.mainContext)
            Issue.record("Un clip sans média ne doit pas accepter un allongement.")
        } catch {
            #expect(passage.durationChoice == .automatic)
            #expect(passage.finalDurationCentiseconds == 130)
            #expect(passage.sourceDuration.seconds == 0.65)
        }
    }
}
