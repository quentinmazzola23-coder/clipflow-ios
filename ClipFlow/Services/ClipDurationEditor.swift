import Foundation
import SwiftData
import AVFoundation

/// Changes a validated clip only after proving that its video covers the new
/// range. If a longer cache is needed it is written and checked before swapping
/// the references, so a failed edit leaves the previous selection usable.
@MainActor
enum ClipDurationEditor {
    struct EditError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Used by the editor and individual exports: both resolve musical lengths
    /// against the current order, window and detected tempo, not a stale BPM.
    static func rhythmicPlan(for project: ClipProject, map suppliedMap: BeatMap? = nil) async -> MontagePlan? {
        let cachedMap = project.musicFilename.flatMap { MusicStore.cachedBeatMap(musicFilename: $0) }
        guard let map = suppliedMap ?? cachedMap else { return nil }
        let restored = project.montageStartCentiseconds.map { Double($0) / 100 } ?? map.suggestedWindowStart
        let start = map.nearestBeat(to: restored)
        let density = CutDensity(rawValue: project.montageDensityRaw) ?? .standard
        var candidates: [MontageClipCandidate] = []
        for (index, passage) in project.orderedPassages.enumerated() {
            guard !Task.isCancelled, passage.status != .rejete else { continue }
            var selectedSource = MediaAvailabilityService.exportSource(for: passage)
            // Match the montage's default cache selection. Explicit durations
            // always use the full-quality unsmoothed range so a short smoothing
            // cache cannot truncate a newly lengthened clip.
            if passage.durationChoice == .automatic, let path = passage.smoothedRangeRelativePath {
                let smoothed = StorageManager.url(forCachedRangeRelativePath: path)
                if FileManager.default.fileExists(atPath: smoothed.path) {
                    selectedSource = MediaAvailabilityService.ExportSource(url: smoothed,
                        rangeInFile: CMTimeRange(start: .zero, duration: passage.sourceDuration))
                }
            }
            guard let source = selectedSource else { continue }
            let asset = AVURLAsset(url: source.url)
            defer { withExtendedLifetime(asset) {} }
            guard let tracks = try? await asset.loadTracks(withMediaType: .video),
                  let track = tracks.first, let range = try? await track.load(.timeRange) else { continue }
            candidates.append(MontageClipCandidate(id: index,
                startInFile: CMTimeMaximum(source.rangeInFile.start, range.start), fileDuration: range.end,
                speed: RationalSpeed(numerator: passage.speedNumerator, denominator: passage.speedDenominator),
                durationChoice: passage.durationChoice))
        }
        return MontagePlanner.plan(map: map, density: density, clips: candidates, windowStart: start)
    }

    static func resolvedDuration(_ choice: ClipDurationChoice, passage: Passage,
                                 map: BeatMap?, musicStart: Double?) -> ExactDuration? {
        guard let time = resolvedTime(choice, passage: passage, map: map, musicStart: musicStart) else { return nil }
        return TimeMath.finalDuration(source: time, speed: .real)
    }

    private static func resolvedTime(_ choice: ClipDurationChoice, passage: Passage,
                                     map: BeatMap?, musicStart: Double?) -> CMTime? {
        switch choice {
        case .automatic: return ExactDuration(centiseconds: passage.finalDurationCentiseconds).cmTime
        case .exact(let value):
            guard (10...360_000).contains(value) else { return nil }
            return ExactDuration(centiseconds: value).cmTime
        case .beats(let units):
            guard units > 0, let map,
                  let first = map.beatTimes.firstIndex(where: {
                      $0 >= (musicStart ?? map.suggestedWindowStart)
                  }) else { return nil }
            let start = musicStart ?? map.beatTimes[first]
            let position = map.beatPosition(at: start) ?? Double(first)
            guard let end = map.time(atBeatPosition: position + Double(units) / 2) else { return nil }
            return CMTimeSubtract(CMTime(seconds: end, preferredTimescale: 600),
                                  CMTime(seconds: start, preferredTimescale: 600))
        }
    }

    static func apply(_ choice: ClipDurationChoice, to passage: Passage,
                      map: BeatMap?, musicStart: Double?, in context: ModelContext) async throws {
        try requireIdle()
        guard let final = resolvedDuration(choice, passage: passage, map: map, musicStart: musicStart) else {
            throw EditError(message: "Choisissez une durée valide. Pour les temps, choisissez d’abord une musique et attendez son analyse.")
        }
        let speed = RationalSpeed(numerator: passage.speedNumerator, denominator: passage.speedDenominator)
        let musicalTime = resolvedTime(choice, passage: passage, map: map, musicStart: musicStart) ?? final.cmTime
        let preciseSource = CMTimeMultiplyByRatio(musicalTime, multiplier: Int32(speed.numerator),
                                                  divisor: Int32(speed.denominator))
        // The cache must cover both the rational musical boundary and the
        // rounded individual-export duration, whichever needs more video.
        let required = CMTimeMaximum(TimeMath.sourceDuration(final: final, speed: speed), preciseSource)
        var replacement: (filename: String, offset: CMTime)?
        let existing = MediaAvailabilityService.exportSource(for: passage)
        let existingCovers = await covers(existing?.url, start: existing?.rangeInFile.start, duration: required)
        if choice != .automatic && !existingCovers {
            guard let path = passage.rush?.localSourceRelativePath else {
                throw EditError(message: "Le média conservé est trop court pour cette durée. Réimportez le rush original pour allonger ce clip.")
            }
            let source = StorageManager.url(forSourceRelativePath: path)
            guard await covers(source, start: passage.start, duration: required) else {
                throw EditError(message: "Cette durée dépasse la fin de la vidéo à partir du début de ce clip. Choisissez une durée plus courte.")
            }
            let filename = "range-\(UUID().uuidString).mov"
            let destination = StorageManager.url(forCachedRangeRelativePath: filename)
            let sourceAsset = AVURLAsset(url: source)
            defer { withExtendedLifetime(sourceAsset) {} }
            let tracks = try await sourceAsset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else { throw EditError(message: "La source ne contient pas de vidéo.") }
            let trackRange = try await track.load(.timeRange)
            let end = CMTimeMinimum(trackRange.end,
                CMTimeAdd(CMTimeAdd(passage.start, required), CMTime(value: 1, timescale: 5)))
            guard let offset = await ProjectEditorView.remuxRange(source: source, destination: destination,
                                                                  start: passage.start, end: end),
                  await covers(destination, start: CMTimeSubtract(passage.start, offset), duration: required) else {
                try? FileManager.default.removeItem(at: destination)
                throw EditError(message: "Impossible de préparer la nouvelle plage vidéo. La durée précédente est conservée.")
            }
            StorageManager.excludeFromBackup(destination)
            replacement = (filename, offset)
        }
        do { try Task.checkCancellation(); try requireIdle() }
        catch {
            if let replacement { try? FileManager.default.removeItem(at: StorageManager.url(forCachedRangeRelativePath: replacement.filename)) }
            throw error
        }
        let previous = (passage.durationChoiceRaw, passage.durationBeatHalfUnits,
                        passage.finalDurationCentiseconds, passage.sourceDurationValue,
                        passage.sourceDurationTimescale, passage.cachedRangeRelativePath,
                        passage.cachedRangeOffsetValue, passage.cachedRangeOffsetTimescale,
                        passage.exportStateRaw, passage.lastExportError, passage.smoothedRangeRelativePath)
        passage.durationChoice = choice
        if choice != .automatic {
            passage.finalDurationCentiseconds = final.centiseconds
            passage.sourceDurationValue = required.value
            passage.sourceDurationTimescale = required.timescale
        }
        if let replacement {
            passage.cachedRangeRelativePath = replacement.filename
            passage.cachedRangeOffsetValue = replacement.offset.value
            passage.cachedRangeOffsetTimescale = replacement.offset.timescale
        }
        passage.smoothedRangeRelativePath = nil
        passage.exportState = .notExported
        passage.lastExportError = nil
        do { try context.save() }
        catch {
            (passage.durationChoiceRaw, passage.durationBeatHalfUnits,
             passage.finalDurationCentiseconds, passage.sourceDurationValue,
             passage.sourceDurationTimescale, passage.cachedRangeRelativePath,
             passage.cachedRangeOffsetValue, passage.cachedRangeOffsetTimescale,
             passage.exportStateRaw, passage.lastExportError, passage.smoothedRangeRelativePath) = previous
            if let replacement { try? FileManager.default.removeItem(at: StorageManager.url(forCachedRangeRelativePath: replacement.filename)) }
            throw error
        }
        if replacement != nil, let old = previous.5 {
            try? FileManager.default.removeItem(at: StorageManager.url(forCachedRangeRelativePath: old))
        }
        if let old = previous.10 {
            try? FileManager.default.removeItem(at: StorageManager.url(forCachedRangeRelativePath: old))
        }
    }

    private static func requireIdle() throws {
        guard !RenderQueueController.shared.isBusy(), !MontageExportController.shared.hasCheckpoint, !MontageExportController.shared.isExporting else {
            throw EditError(message: "Un export utilise actuellement les clips. Attendez sa fin avant de modifier une durée.")
        }
    }

    private static func covers(_ url: URL?, start: CMTime?, duration: CMTime) async -> Bool {
        guard let url, let start else { return false }
        let asset = AVURLAsset(url: url)
        defer { withExtendedLifetime(asset) {} }
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first, let range = try? await track.load(.timeRange) else { return false }
        return CMTimeCompare(start, range.start) >= 0
            && CMTimeCompare(CMTimeAdd(start, duration), range.end) <= 0
    }
}
