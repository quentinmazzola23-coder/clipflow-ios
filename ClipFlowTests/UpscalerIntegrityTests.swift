import Testing
import Foundation
import AVFoundation
import CoreVideo
import VideoToolbox
import UIKit
@testable import ClipFlow

/// Exercise the real second export pass, including Core Image and HEVC. A
/// grayscale-only fixture would miss matrix/chroma errors in saturated areas.
@Suite(.serialized)
struct UpscalerIntegrityTests {
    private func failure(_ message: String) -> NSError {
        NSError(domain: "UpscalerIntegrityTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func makeSource(color: VideoColorMetadata, frameCount: Int = 12,
                            cameraHLG: Bool = false) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("upscale-source-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var finished = false
        defer {
            if !finished {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
            }
        }
        var compression: [String: Any] = [
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
            AVVideoAverageBitRateKey: 2_000_000,
        ]
        if cameraHLG {
            compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] =
                kVTHDRMetadataInsertionMode_Auto as String
            compression[kVTCompressionPropertyKey_PreserveDynamicHDRMetadata as String] = false
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 180,
            AVVideoColorPropertiesKey: color.writerProperties,
            AVVideoCompressionPropertiesKey: compression,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: 320,
                kCVPixelBufferHeightKey as String: 180,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ])
        guard writer.canAdd(input) else { throw failure("Fixture video input refused") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failure("Fixture writer failed") }
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(adaptor.pixelBufferPool)
        // Every frame in this color chart is identical. Leave the pixels
        // immutable while the encoder retains the buffer at multiple times.
        var candidate: CVPixelBuffer?
        #expect(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &candidate) == kCVReturnSuccess)
        let buffer = try #require(candidate)
        color.apply(to: buffer)
        if cameraHLG {
            let ambient = Data([0, 0x2f, 0xe9, 0xa0, 0x3d, 0x13, 0x40, 0x42])
            CVBufferSetAttachment(buffer, kCVImageBufferAmbientViewingEnvironmentKey,
                                  ambient as CFData, .shouldPropagate)
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<2 {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                let pixels = base.advanced(by: row * stride).assumingMemoryBound(to: UInt16.self)
                for column in 0..<320 {
                    let band = min(2, column * 3 / 320)
                    let code: UInt16
                    if plane == 0 {
                        code = [UInt16(300), 520, 772][band]
                    } else {
                        let cb: [UInt16] = [440, 512, 572]
                        let cr: [UInt16] = [590, 512, 480]
                        code = column.isMultiple(of: 2) ? cb[band] : cr[band]
                    }
                    pixels[column] = code << 6
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for frame in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard writer.status == .writing else { throw writer.error ?? failure("Fixture writer stopped") }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else {
                throw writer.error ?? failure("Fixture frame refused")
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frameCount), timescale: 30))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? failure("Fixture unfinished") }
        finished = true
        return url
    }

    private func patches(_ url: URL, yFraction: Double = 0.5, at time: CMTime = .zero) async throws -> [(Double, Double, Double)] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: time, duration: CMTime(value: 1, timescale: 10))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            AVVideoAllowWideColorKey: true,
        ])
        reader.add(output)
        guard reader.startReading(), let sample = output.copyNextSampleBuffer(),
              let buffer = CMSampleBufferGetImageBuffer(sample) else {
            throw reader.error ?? failure("Cannot read exported patches")
        }
        defer { reader.cancelReading() }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let yBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        let uvBase = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let centerY = Int(Double(CVPixelBufferGetHeight(buffer)) * yFraction)
        return [1, 3, 5].map { sixths in
            let centerX = CVPixelBufferGetWidth(buffer) * sixths / 6
            var luma = 0.0, cb = 0.0, cr = 0.0
            for y in (centerY - 4)..<(centerY + 4) {
                let yRow = yBase.advanced(by: y * yStride).assumingMemoryBound(to: UInt16.self)
                let uvRow = uvBase.advanced(by: (y / 2) * uvStride).assumingMemoryBound(to: UInt16.self)
                for x in (centerX - 4)..<(centerX + 4) {
                    luma += Double(yRow[x] >> 6)
                    cb += Double(uvRow[(x / 2) * 2] >> 6)
                    cr += Double(uvRow[(x / 2) * 2 + 1] >> 6)
                }
            }
            return (luma / 64, cb / 64, cr / 64)
        }
    }

    @Test("Upscaling preserves SDR, HLG and PQ pixels and color tags", arguments: ["sdr", "hlg", "pq"])
    func upscalePreservesColor(label: String) async throws {
        let color = RenderColorProfile.resolve(colorimetry: label, requestedCodec: "hevc").metadata
        let source = try await makeSource(color: color)
        defer { try? FileManager.default.removeItem(at: source) }
        let output = try await MontageUpscaler.upscale(source: source,
            to: CGSize(width: 640, height: 360), overlays: [], frameRate: 30) { _ in }
        defer { try? FileManager.default.removeItem(at: output) }
        let asset = AVURLAsset(url: output)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let actualMetadata = VideoColorMetadata(formatDescriptions: try await track.load(.formatDescriptions))
        #expect(actualMetadata == color)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 640, height: 360))
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 0.4) < 1.0 / 30)
        let before = try await patches(source)
        let after = try await patches(output)
        for (original, actual) in zip(before, after) {
            #expect(abs(actual.0 - original.0) < 20, "Upscale changed luminance for \(label)")
            #expect(abs(actual.1 - original.1) < 12, "Upscale changed Cb for \(label)")
            #expect(abs(actual.2 - original.2) < 12, "Upscale changed Cr for \(label)")
        }
    }

    @Test("Adding SDR footage on either side keeps the HDR shot's colors without overlays",
          .timeLimit(.minutes(5)))
    func mixedMontagePreservesHDRShots() async throws {
        let hlg = RenderColorProfile.resolve(colorimetry: "hlg", requestedCodec: "hevc").metadata
        let hdr = try await makeSource(color: hlg, cameraHLG: true)
        defer { try? FileManager.default.removeItem(at: hdr) }
        let sdr = try await makeSource(color: .rec709)
        defer { try? FileManager.default.removeItem(at: sdr) }
        let music = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        try makeMusic(at: music, duration: 2)
        defer { try? FileManager.default.removeItem(at: music) }
        let span = CMTime(value: 12, timescale: 30)
        let range = CMTimeRange(start: .zero, duration: span)
        var references = [0: try await patches(hdr)]
        for order in [[1], [0], [1, 0, 1, 0], [0, 1, 0, 1]] {
            let placements = order.enumerated().map { index, id in
                MontagePlacement(clipID: id, slotIndex: index, sourceRange: range,
                                 timelineStart: CMTimeMultiply(span, multiplier: Int32(index)),
                                 timelineDuration: span, section: .verse)
            }
            let plan = MontagePlan(placements: placements, skippedClipIDs: [],
                                   totalDuration: CMTimeMultiply(span, multiplier: Int32(order.count)),
                                   musicStart: .zero)
            var montage = try await MontageComposer.build(plan: plan, sources: [0: hdr, 1: sdr],
                                                          musicURL: music, outputFormat: .landscape,
                                                          renderAtNativeSize: true)
            montage.outputSize = montage.renderSize
            // Compare SDR samples after converting the isolated reference to
            // the same HLG space used for the mixed timelines.
            if order == [1] { hlg.apply(to: montage.videoComposition) }
            let url = try await MontageComposer.export(montage, outputFilename: "\(UUID()).mov") { _ in }
            defer { try? FileManager.default.removeItem(at: url) }
            let asset = AVURLAsset(url: url)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let tags = VideoColorMetadata.declaredProfile(in: try await track.load(.formatDescriptions))
            #expect(tags == hlg)
            if order == [1] {
                references[1] = try await patches(url)
                continue
            }
            // Exercise the second encode on the identical timeline with no
            // overlays. Compare both stages separately to locate a shift.
            let finished = try await MontageUpscaler.upscale(source: url, to: montage.renderSize,
                                                              overlays: [], frameRate: 60) { _ in }
            defer { try? FileManager.default.removeItem(at: finished) }
            for placement in placements {
                let reference = try #require(references[placement.clipID])
                let time = CMTimeAdd(placement.timelineStart, CMTime(value: 1, timescale: 5))
                for stage in [url, finished] {
                    let output = try await patches(stage, at: time)
                    for (src, dst) in zip(reference, output) {
                        #expect(abs(src.0 - dst.0) < 24, "Luma shift at \(stage.lastPathComponent)")
                        #expect(abs(src.1 - dst.1) < 16, "Cb shift at \(stage.lastPathComponent)")
                        #expect(abs(src.2 - dst.2) < 16, "Cr shift at \(stage.lastPathComponent)")
                    }
                }
            }
        }
    }

    @Test("The full montage keeps the clip colors outside the logo",
          .timeLimit(.minutes(3)), arguments: ["sdr", "hlg", "pq"])
    func montageLogoPreservesBackground(label: String) async throws {
        let color = RenderColorProfile.resolve(colorimetry: label, requestedCodec: "hevc").metadata
        let source = try await makeSource(color: color)
        let temporary = FileManager.default.temporaryDirectory
        let token = UUID().uuidString
        let music = temporary.appendingPathComponent("montage-music-\(token).m4a")
        let logo = temporary.appendingPathComponent("montage-logo-\(token).png")
        defer {
            for file in [source, music, logo] { try? FileManager.default.removeItem(at: file) }
        }
        try makeMusic(at: music, duration: 1)
        let logoImage = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 24)).image { context in
            UIColor(red: 249 / 255.0, green: 242 / 255.0, blue: 232 / 255.0, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 24))
        }
        let imported = OverlayStore.url(forImageNamed: try OverlayStore.saveImage(logoImage))
        defer { try? FileManager.default.removeItem(at: imported) }
        try FileManager.default.copyItem(at: imported, to: logo)

        let clipDuration = CMTime(value: 2, timescale: 5)
        let totalDuration = CMTimeMultiply(clipDuration, multiplier: 2)
        let clip = CMTimeRange(start: .zero, duration: clipDuration)
        let plan = MontagePlan(placements: [
            MontagePlacement(clipID: 0, slotIndex: 0, sourceRange: clip,
                             timelineStart: .zero, timelineDuration: clipDuration, section: .verse),
            MontagePlacement(clipID: 1, slotIndex: 1, sourceRange: clip,
                             timelineStart: clipDuration, timelineDuration: clipDuration, section: .verse),
        ], skippedClipIDs: [], totalDuration: totalDuration, musicStart: .zero)
        var montage = try await MontageComposer.build(
            plan: plan, sources: [0: source, 1: source], musicURL: music,
            outputFormat: .landscape, renderAtNativeSize: true)
        // Keep the fixture small and exercise the logo path at matching size.
        montage.outputSize = montage.renderSize
        let overlay = ResolvedOverlay(
            kind: .image, text: "", imageURL: logo,
            centerX: 1.0 / 6, centerY: 0.25, opacity: 1, relativeWidth: 0.18,
            start: .zero, duration: totalDuration, stackOrder: 0)
        let clean = try await MontageComposer.export(
            montage, outputFilename: "montage-clean-\(token).mov") { _ in }
        defer { try? FileManager.default.removeItem(at: clean) }
        let branded = try await MontageComposer.export(
            montage, outputFilename: "montage-branded-\(token).mov", overlays: [overlay]) { _ in }
        defer { try? FileManager.default.removeItem(at: branded) }

        let sourceColors = try await patches(source)
        let plainColors = try await patches(clean)
        let brandedColors = try await patches(branded)
        for ((original, plain), withLogo) in zip(zip(sourceColors, plainColors), brandedColors) {
            #expect(abs(plain.0 - original.0) < 24)
            #expect(abs(plain.1 - original.1) < 16)
            #expect(abs(plain.2 - original.2) < 16)
            #expect(abs(withLogo.0 - plain.0) < 20)
            #expect(abs(withLogo.1 - plain.1) < 12)
            #expect(abs(withLogo.2 - plain.2) < 12, "The overlay increased the red component")
        }
        let logoPixel = try await patches(branded, yFraction: 0.25)[0]
        let samePixel = try await patches(clean, yFraction: 0.25)[0]
        checkCream(logoPixel, label: label)
        #expect(logoPixel.0 > samePixel.0 + 60, "The overlay is visible in the output")

        let result = AVURLAsset(url: branded)
        let track = try #require(try await result.loadTracks(withMediaType: .video).first)
        let outputColor = VideoColorMetadata(formatDescriptions: try await track.load(.formatDescriptions))
        #expect(outputColor == color)
        // AVFoundation's first AAC encode can add priming and padding.
        // Compare both files the app really produced, down to decoded samples.
        let referenceAudio = try await measureAudio(clean)
        let audio = try await measureAudio(branded)
        #expect(abs(audio.duration - referenceAudio.duration) < 1.0 / 48_000)
        #expect(audio.sampleCount == referenceAudio.sampleCount)
        #expect(abs(audio.rms - referenceAudio.rms) < 0.00001)
        #expect(audio.rms > 0.08)
        let verification = try await VideoRenderPipeline.verify(outputURL: branded)
        #expect(verification.frameCount == 48)
    }

    @Test("System export preserves 64 short cuts, the overlay, colors and soundtrack",
          .timeLimit(.minutes(5)), arguments: ["sdr", "hlg", "pq"])
    func systemExportAfterWriterFailure(label: String) async throws {
        let color = RenderColorProfile.resolve(colorimetry: label, requestedCodec: "hevc").metadata
        let source = try await makeSource(color: color)
        defer { try? FileManager.default.removeItem(at: source) }
        let music = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: music) }
        let slot = CMTime(value: 177, timescale: 1000)
        let total = CMTimeMultiply(slot, multiplier: 64)
        try makeMusic(at: music, duration: 12)
        let placements = (0..<64).map { index in
            MontagePlacement(clipID: index, slotIndex: index,
                             sourceRange: CMTimeRange(start: .zero, duration: slot),
                             timelineStart: CMTimeMultiply(slot, multiplier: Int32(index)),
                             timelineDuration: slot, section: .verse)
        }
        let plan = MontagePlan(placements: placements, skippedClipIDs: [],
                               totalDuration: total, musicStart: .zero)
        let sources = Dictionary(uniqueKeysWithValues: (0..<64).map { ($0, source) })
        var montage = try await MontageComposer.build(plan: plan, sources: sources, musicURL: music,
                                                       outputFormat: .landscape, renderAtNativeSize: true)
        montage.outputSize = montage.renderSize
        let base = try await MontageComposer.export(montage, outputFilename: "\(UUID()).mov") { _ in }
        defer { try? FileManager.default.removeItem(at: base) }
        let logo = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: logo) }
        let logoImage = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 24)).image { context in
            UIColor(red: 249 / 255.0, green: 242 / 255.0, blue: 232 / 255.0, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 24))
        }
        let imported = OverlayStore.url(forImageNamed: try OverlayStore.saveImage(logoImage))
        defer { try? FileManager.default.removeItem(at: imported) }
        try FileManager.default.copyItem(at: imported, to: logo)
        let overlay = ResolvedOverlay(kind: .image, text: "", imageURL: logo,
                                      centerX: 1.0 / 6, centerY: 0.25, opacity: 1, relativeWidth: 0.18,
                                      start: .zero, duration: total, stackOrder: 0)
        let size = CGSize(width: 640, height: 360)
        let finished = try await MontageUpscaler.systemExport(source: base, to: size, overlays: [overlay],
                                                              frameRate: 60) { _ in }
        defer { try? FileManager.default.removeItem(at: finished) }
        let asset = AVURLAsset(url: finished)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let actualSize = try await track.load(.naturalSize)
        #expect(actualSize == size)
        let tags = VideoColorMetadata(formatDescriptions: try await track.load(.formatDescriptions))
        #expect(tags == color)
        let beforeAudio = try await measureAudio(base)
        let afterAudio = try await measureAudio(finished)
        #expect(abs(afterAudio.duration - beforeAudio.duration) < 0.025)
        #expect(afterAudio.rms > 0.08)
        let before = try await patches(base)
        let last = CMTimeSubtract(total, CMTime(value: 1, timescale: 60))
        let after = try await patches(finished, at: last)
        for (src, dst) in zip(before, after) {
            #expect(abs(src.0 - dst.0) < 24)
            #expect(abs(src.1 - dst.1) < 16)
            #expect(abs(src.2 - dst.2) < 16)
        }
        let logoPatch = try await patches(finished, yFraction: 0.25)[0]
        checkCream(logoPatch, label: label)
        #expect(logoPatch.0 > before[0].0 + 60)
    }

    @Test func cancelledUpscaleDoesNotCreateAnOutput() async throws {
        let source = try await makeSource(color: .rec709)
        defer { try? FileManager.default.removeItem(at: source) }
        let expectedOutput = source.deletingLastPathComponent()
            .appendingPathComponent("up-" + source.lastPathComponent)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MontageUpscaler.upscale(source: source,
                to: CGSize(width: 640, height: 360), overlays: [], frameRate: 30) { _ in }
        }
        do {
            _ = try await task.value
            Issue.record("Cancelled upscale returned successfully")
        } catch is CancellationError { }
        #expect(!FileManager.default.fileExists(atPath: expectedOutput.path))
    }

    // Limited-range 10-bit luma. Warm off-white should sit just below
    // graphics white (940 SDR, 721 HLG, 573 PQ), retaining its warm chroma.
    private func checkCream(_ patch: (Double, Double, Double), label: String) {
        let expected = label == "hlg" ? 705.0 : label == "pq" ? 562.0 : 895.0
        #expect(abs(patch.0 - expected) < 24, "Imported cream luma: \(patch.0), target \(expected) for \(label)")
        #expect(patch.1 < patch.2, "Cream hue lost in \(label)")
    }

    private func makeMusic(at url: URL, duration: Double) throws {
        let rate = 48_000.0
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let length = AVAudioFrameCount(rate * duration)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length))
        buffer.frameLength = length
        let channel = try #require(buffer.floatChannelData?.pointee)
        for frame in 0..<Int(length) {
            channel[frame] = Float(0.2 * sin(2 * .pi * 440 * Double(frame) / rate))
        }
        // AAC is the actual soundtrack format normally passed to the second
        // export pass. Close the file before opening it through AVFoundation.
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    private struct AudioMeasurement {
        var duration: Double
        var sampleCount: Int
        var rms: Double
    }

    private final class CancellationHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<URL, Error>?
        private var requested = false
        private var lastProgress = ContinuousClock.now

        func advanced() {
            lock.lock()
            lastProgress = .now
            lock.unlock()
        }

        func isStalled() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return lastProgress.duration(to: .now) > .seconds(90)
        }

        func install(_ task: Task<URL, Error>) {
            lock.lock()
            self.task = task
            let shouldCancel = requested
            lock.unlock()
            if shouldCancel { task.cancel() }
        }

        func cancel() {
            lock.lock()
            requested = true
            let pending = task
            lock.unlock()
            pending?.cancel()
        }
    }

    private func measureAudio(_ url: URL) async throws -> AudioMeasurement {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == 1, "The exported soundtrack must still exist")
        let track = try #require(tracks.first)
        let range = try await track.load(.timeRange)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? failure("Cannot read soundtrack") }
        var sampleCount = 0
        var scalarCount = 0
        var sumOfSquares = 0.0
        while let sample = output.copyNextSampleBuffer() {
            sampleCount += CMSampleBufferGetNumSamples(sample)
            let block = try #require(CMSampleBufferGetDataBuffer(sample))
            let byteCount = CMBlockBufferGetDataLength(block)
            guard byteCount > 0 else { continue }
            var values = [Float](repeating: 0, count: byteCount / MemoryLayout<Float>.size)
            let status = values.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount,
                                           destination: bytes.baseAddress!)
            }
            #expect(status == noErr)
            scalarCount += values.count
            for value in values { sumOfSquares += Double(value) * Double(value) }
        }
        guard reader.status == .completed else {
            throw reader.error ?? failure("Incomplete soundtrack decode")
        }
        return AudioMeasurement(duration: range.duration.seconds, sampleCount: sampleCount,
                                rms: sqrt(sumOfSquares / Double(max(1, scalarCount))))
    }

    @Test("Concurrent audio/video export completes or cancels without deadlock",
          .timeLimit(.minutes(6)), arguments: [false, true])
    func upscalePreservesAudioTrackAndSamples(cancelDuringVideo: Bool) async throws {
        let duration = CMTime(value: 10, timescale: 1)
        let video = try await makeSource(color: .rec709, frameCount: 300)
        let music = FileManager.default.temporaryDirectory
            .appendingPathComponent("upscale-music-\(UUID().uuidString).m4a")
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("upscale-with-audio-\(UUID().uuidString).mov")
        defer {
            for url in [video, music, source] { try? FileManager.default.removeItem(at: url) }
        }
        try makeMusic(at: music, duration: duration.seconds)
        let videoAsset = AVURLAsset(url: video)
        let musicAsset = AVURLAsset(url: music)
        let videoTrack = try #require(try await videoAsset.loadTracks(withMediaType: .video).first)
        let audioTrack = try #require(try await musicAsset.loadTracks(withMediaType: .audio).first)
        let composition = AVMutableComposition()
        let composedVideo = try #require(composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let composedAudio = try #require(composition.addMutableTrack(
            withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try composedVideo.insertTimeRange(CMTimeRange(start: .zero, duration: duration),
                                          of: videoTrack, at: .zero)
        try composedAudio.insertTimeRange(CMTimeRange(start: .zero, duration: duration),
                                          of: audioTrack, at: .zero)
        let exporter = try #require(AVAssetExportSession(asset: composition,
                                                        presetName: AVAssetExportPresetPassthrough))
        try await exporter.export(to: source, as: .mov)
        let before = try await measureAudio(source)
        #expect(before.sampleCount >= 478_000, "The fixture must contain ten seconds of music")
        #expect(before.rms > 0.1, "The fixture must contain audible samples")

        let cancellation = CancellationHandle()
        let worker = Task {
            try await MontageUpscaler.upscale(source: source,
                to: CGSize(width: 640, height: 360), overlays: [], frameRate: 30) { progress in
                    cancellation.advanced()
                    if cancelDuringVideo && progress >= 0.1 { cancellation.cancel() }
                }
        }
        cancellation.install(worker)
        let watchdog = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(5))
                if cancellation.isStalled() {
                    Issue.record("No video export progress for 90 seconds")
                    cancellation.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        let output: URL
        do {
            output = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
        } catch is CancellationError {
            #expect(cancelDuringVideo)
            let partial = source.deletingLastPathComponent()
                .appendingPathComponent("up-" + source.lastPathComponent)
            #expect(!FileManager.default.fileExists(atPath: partial.path),
                    "Cancellation left a partially written export")
            return
        }
        watchdog.cancel()
        defer { try? FileManager.default.removeItem(at: output) }
        #expect(!cancelDuringVideo, "An in-flight cancellation was ignored")
        let after = try await measureAudio(output)
        #expect(abs(after.duration - before.duration) < 1.0 / 48_000)
        #expect(after.sampleCount == before.sampleCount, "The second pass dropped or added audio samples")
        #expect(abs(after.rms - before.rms) < 0.00001, "The copied soundtrack changed or became silent")
        let verified = try await VideoRenderPipeline.verify(outputURL: output)
        #expect(verified.frameCount == 300, "The audio phase must not truncate the video phase")
    }
}
