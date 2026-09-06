import Testing
import Foundation
import AVFoundation
import CoreVideo
import VideoToolbox
@testable import ClipFlow

/// Exercise the real second export pass, including Core Image and HEVC. A
/// grayscale-only fixture would miss matrix/chroma errors in saturated areas.
@Suite(.serialized)
struct UpscalerIntegrityTests {
    private func failure(_ message: String) -> NSError {
        NSError(domain: "UpscalerIntegrityTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func makeSource(color: VideoColorMetadata) async throws -> URL {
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
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: 320,
            AVVideoHeightKey: 180,
            AVVideoColorPropertiesKey: color.writerProperties,
            AVVideoCompressionPropertiesKey: [
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
                AVVideoAverageBitRateKey: 2_000_000,
            ],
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
        for frame in 0..<12 {
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard writer.status == .writing else { throw writer.error ?? failure("Fixture writer stopped") }
                try await Task.sleep(for: .milliseconds(2))
            }
            var candidate: CVPixelBuffer?
            #expect(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &candidate) == kCVReturnSuccess)
            let buffer = try #require(candidate)
            color.apply(to: buffer)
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
                            code = [UInt16(300), 520, 820][band]
                        } else {
                            let cb: [UInt16] = [440, 512, 550]
                            let cr: [UInt16] = [590, 512, 470]
                            code = column.isMultiple(of: 2) ? cb[band] : cr[band]
                        }
                        pixels[column] = code << 6
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else {
                throw writer.error ?? failure("Fixture frame refused")
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 12, timescale: 30))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? failure("Fixture unfinished") }
        finished = true
        return url
    }

    private func patches(_ url: URL) async throws -> [(Double, Double, Double)] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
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
        let centerY = CVPixelBufferGetHeight(buffer) / 2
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
}
