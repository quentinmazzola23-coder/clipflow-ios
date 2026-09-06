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

    @Test func musicalExtensionBuildsCacheCoveringRationalBeatBeyondRoundedCentisecond() async throws {
        let store = try container()
        let sourceName = "duration-source-\(UUID().uuidString).mov"
        let oldName = "duration-cache-\(UUID().uuidString).mov"
        let sourceURL = StorageManager.url(forSourceRelativePath: sourceName)
        let oldURL = StorageManager.url(forCachedRangeRelativePath: oldName)
        let generatedSource = try await SyntheticVideoFactory.makeClip(fps: 60, frames: 120)
        let generatedCache = try await SyntheticVideoFactory.makeClip(fps: 60, frames: 6)
        try FileManager.default.moveItem(at: generatedSource, to: sourceURL)
        try FileManager.default.moveItem(at: generatedCache, to: oldURL)
        let rush = Rush()
        rush.localSourceRelativePath = sourceName
        let passage = Passage()
        passage.rush = rush
        passage.setStart(CMTime(value: 1, timescale: 2))
        passage.cachedRangeRelativePath = oldName
        passage.cachedRangeOffsetValue = 1
        passage.cachedRangeOffsetTimescale = 2
        passage.finalDurationCentiseconds = 10
        passage.sourceDurationValue = 1
        passage.sourceDurationTimescale = 20
        store.mainContext.insert(rush)
        store.mainContext.insert(passage)
        try store.mainContext.save()
        defer {
            try? FileManager.default.removeItem(at: sourceURL)
            try? FileManager.default.removeItem(at: oldURL)
            if let path = passage.cachedRangeRelativePath {
                try? FileManager.default.removeItem(at: StorageManager.url(forCachedRangeRelativePath: path))
            }
        }
        let music = BeatMap(bpm: 180, beatTimes: [0, 1.0 / 3, 2.0 / 3, 1],
                            energies: [1, 1, 1, 1], sections: [.drop, .drop, .drop, .drop],
                            duration: 1, suggestedWindowStart: 0, waveform: [])
        try await ClipDurationEditor.apply(.beats(halfUnits: 2), to: passage,
                                           map: music, musicStart: 0, in: store.mainContext)
        #expect(passage.cachedRangeRelativePath != oldName)
        #expect(passage.finalDurationCentiseconds == 33)
        #expect(CMTimeCompare(passage.sourceDuration, CMTime(value: 1, timescale: 6)) >= 0)
        let source = try #require(MediaAvailabilityService.exportSource(for: passage))
        let asset = AVURLAsset(url: source.url)
        defer { withExtendedLifetime(asset) {} }
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let range = try await track.load(.timeRange)
        #expect(CMTimeCompare(source.rangeInFile.end, range.end) <= 0)
    }
}
