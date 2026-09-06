import Testing
import CoreMedia
@testable import ClipFlowPipeline

struct ClipDurationTests {
    @Test func smoothingWindowAtPointTwoRebasesFourSecondClipToZero() throws {
        let sourceStart = CMTime(value: 1, timescale: 5)
        let duration = CMTime(value: 4, timescale: 1)
        let originalRange = CMTimeRange(start: sourceStart, duration: duration)
        let plan = MontagePlan(placements: [MontagePlacement(clipID: 8, slotIndex: 3,
            sourceRange: originalRange, timelineStart: CMTime(value: 12, timescale: 1),
            timelineDuration: duration, section: .drop)], skippedClipIDs: [],
            totalDuration: CMTime(value: 16, timescale: 1), musicStart: CMTime(value: 20, timescale: 1))
        let rebased = try #require(MontagePlanner.rebasingSource(in: plan, clipID: 8,
            originalWindow: originalRange, replacementVideoRange: CMTimeRange(start: .zero, duration: duration)))
        #expect(rebased.placements[0].sourceRange.start == .zero)
        #expect(rebased.placements[0].sourceRange.end.seconds == 4)
        #expect(rebased.placements[0].timelineStart == plan.placements[0].timelineStart)
        #expect(rebased.totalDuration == plan.totalDuration)
        #expect(rebased.musicStart == plan.musicStart)
        #expect(plan.placements[0].sourceRange.start == sourceStart)
    }

    @Test func smoothingRejectsShorterExistingCacheWithoutChangingOriginalPlan() {
        let source = CMTimeRange(start: CMTime(value: 1, timescale: 5), duration: CMTime(value: 4, timescale: 1))
        let plan = MontagePlan(placements: [MontagePlacement(clipID: 0, slotIndex: 0,
            sourceRange: source, timelineStart: .zero, timelineDuration: source.duration, section: .drop)],
            skippedClipIDs: [], totalDuration: source.duration, musicStart: .zero)
        let shorter = CMTimeRange(start: .zero, duration: CMTime(value: 239, timescale: 60))
        #expect(MontagePlanner.rebasingSource(in: plan, clipID: 0,
            originalWindow: source, replacementVideoRange: shorter) == nil)
        #expect(plan.placements[0].sourceRange == source)
    }

    @Test func smoothingRebasesSubrangeAndLeavesOtherClipUntouched() throws {
        let original = CMTimeRange(start: CMTime(value: 2, timescale: 1), duration: CMTime(value: 4, timescale: 1))
        let selected = CMTimeRange(start: CMTime(value: 3, timescale: 1), duration: CMTime(value: 2, timescale: 1))
        let first = MontagePlacement(clipID: 1, slotIndex: 0, sourceRange: selected,
            timelineStart: .zero, timelineDuration: selected.duration, section: .drop)
        let second = MontagePlacement(clipID: 2, slotIndex: 1, sourceRange: selected,
            timelineStart: selected.duration, timelineDuration: selected.duration, section: .verse)
        let plan = MontagePlan(placements: [first, second], skippedClipIDs: [],
                               totalDuration: CMTime(value: 4, timescale: 1), musicStart: .zero)
        let replacement = CMTimeRange(start: CMTime(value: 1, timescale: 10), duration: original.duration)
        let rebased = try #require(MontagePlanner.rebasingSource(in: plan, clipID: 1,
            originalWindow: original, replacementVideoRange: replacement))
        #expect(rebased.placements[0].sourceRange.start.seconds == 1.1)
        #expect(rebased.placements[0].sourceRange.duration == selected.duration)
        #expect(rebased.placements[1] == second)
    }
    @Test func persistedWindowRoundingDoesNotSkipIntendedBeat() {
        let music = map([0, 0.3366666667, 0.8366666667, 1.6366666667, 2.4366666667])
        let start = music.nearestBeat(to: 0.34)
        let plan = MontagePlanner.plan(map: music, density: .beat1,
            clips: [clip(0, .beats(halfUnits: 2))], windowStart: start)
        #expect(abs(plan.musicStart.seconds - 0.3366666667) < 1.0 / 600)
        #expect(plan.placements[0].timelineDuration.seconds == 0.5)
    }
    private func map(_ times: [Double] = (0...100).map { Double($0) / 2 }) -> BeatMap {
        BeatMap(bpm: 120, beatTimes: times, energies: times.map { _ in 1 },
                sections: times.map { _ in .drop }, duration: times.last ?? 0,
                suggestedWindowStart: 0, waveform: [])
    }

    private func clip(_ id: Int, _ choice: ClipDurationChoice = .automatic,
                      available: Double = 30, speed: RationalSpeed = .half) -> MontageClipCandidate {
        MontageClipCandidate(id: id, startInFile: CMTime(value: 1, timescale: 2),
            fileDuration: CMTime(seconds: available + 0.5, preferredTimescale: 600),
            speed: speed, durationChoice: choice)
    }

    @Test func automaticProjectsRetainExistingPlan() {
        let music = map()
        let clips = (0..<10).map { clip($0) }
        #expect(MontagePlanner.plan(map: music, density: .beats2, clips: clips, windowStart: 0.1)
            == MontagePlanner.plan(slots: music.slots(from: 0.1, density: .beats2), clips: clips, windowStart: 0.1))
    }

    @Test func eachClipHasItsOwnMusicalLengthIncludingThreeBeats() {
        let plan = MontagePlanner.plan(map: map(), density: .beat1,
            clips: [clip(0, .beats(halfUnits: 1)), clip(1, .beats(halfUnits: 6)),
                    clip(2, .beats(halfUnits: 8)), clip(3)], windowStart: 0)
        #expect(plan.placements.map { $0.timelineDuration.seconds } == [0.25, 1.5, 2, 0.5])
        #expect(plan.placements.map { $0.sourceRange.duration.seconds } == [0.125, 0.75, 1, 0.25])
        #expect(plan.totalDuration.seconds == 4.25)
    }

    @Test func beatChoicesFollowDetectedTempoChanges() {
        let music = map([0, 0.4, 0.9, 1.5, 2.2, 3, 3.9])
        let plan = MontagePlanner.plan(map: music, density: .beat1,
            clips: [clip(0, .beats(halfUnits: 4)), clip(1, .beats(halfUnits: 6))], windowStart: 0)
        #expect(plan.placements[0].timelineDuration.seconds == 0.9)
        #expect(plan.placements[1].timelineDuration.seconds == 2.1)
        #expect(plan.totalDuration.seconds == 3)
    }

    @Test func exactSecondsAndBeatsShareContinuousBoundaries() {
        let plan = MontagePlanner.plan(map: map(), density: .beat1,
            clips: [clip(0, .exact(centiseconds: 130)), clip(1, .beats(halfUnits: 6)), clip(2)], windowStart: 0.1)
        #expect(plan.musicStart.seconds == 0.5)
        #expect(plan.placements[0].timelineStart == .zero)
        #expect(plan.placements[0].timelineDuration.seconds == 1.3)
        for index in 1..<plan.placements.count {
            let previous = plan.placements[index - 1]
            #expect(CMTimeCompare(CMTimeAdd(previous.timelineStart, previous.timelineDuration),
                                  plan.placements[index].timelineStart) == 0)
        }
    }

    @Test func insufficientClipDoesNotLeaveGapAndCanBeShortened() {
        let original = MontagePlanner.plan(map: map(), density: .beats8,
            clips: [clip(0), clip(1, available: 0.4), clip(2)], windowStart: 0)
        #expect(original.skippedClipIDs == [1])
        #expect(MontagePlanner.musicEntry(forClipID: 1, in: original).seconds == 4)
        let edited = MontagePlanner.plan(map: map(), density: .beats8,
            clips: [clip(0), clip(1, .beats(halfUnits: 2), available: 0.4), clip(2)], windowStart: 0)
        #expect(edited.skippedClipIDs.isEmpty)
        #expect(edited.placements[1].timelineStart.seconds == 4)
        #expect(edited.placements[1].timelineDuration.seconds == 0.5)
        #expect(edited.placements[2].timelineStart.seconds == 4.5)
    }

    @Test func longExactClipIsNotLimitedToFourSecondSmoothingCache() {
        let plan = MontagePlanner.plan(map: map(), density: .beat1,
            clips: [clip(0, .exact(centiseconds: 1000), available: 5)], windowStart: 0)
        #expect(plan.placements.count == 1)
        #expect(plan.placements[0].sourceRange.duration.seconds == 5)
        #expect(plan.totalDuration.seconds == 10)
    }

    @Test func rationalBeatBoundariesDoNotDriftOverManyClips() {
        let times = (0...400).map { Double($0) * 60 / 137 }
        let plan = MontagePlanner.plan(map: map(times), density: .beat1,
            clips: (0..<200).map { clip($0, .beats(halfUnits: 3)) }, windowStart: 0)
        #expect(plan.placements.count == 200)
        #expect(CMTimeCompare(plan.totalDuration, CMTime(seconds: times[300], preferredTimescale: 600)) == 0)
        for index in 1..<plan.placements.count {
            let previous = plan.placements[index - 1]
            #expect(CMTimeCompare(CMTimeAdd(previous.timelineStart, previous.timelineDuration),
                                  plan.placements[index].timelineStart) == 0)
        }
    }

    @Test func invalidOrOverlongChoicesNeverCreateEmptyOrBlackPlacements() {
        let plan = MontagePlanner.plan(map: map([0, 0.5, 1]), density: .beat1,
            clips: [clip(0, .exact(centiseconds: 0)), clip(1, .beats(halfUnits: 0)),
                    clip(2, .exact(centiseconds: 300)), clip(3, .beats(halfUnits: 2))], windowStart: 0)
        #expect(plan.skippedClipIDs == [0, 1, 2])
        #expect(plan.placements.map(\.clipID) == [3])
        #expect(plan.placements[0].timelineStart == .zero)
    }
}
