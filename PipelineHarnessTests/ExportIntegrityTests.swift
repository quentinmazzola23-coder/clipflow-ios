import Testing
import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreGraphics
import VideoToolbox
@testable import ClipFlowPipeline

/// Exercises the encoded file, including the crop pass used by individual
/// exports. These tests do not require the optical-flow engine or a phone.
@Suite(.serialized)
struct ExportIntegrityTests {
    private struct RGB {
        var r: Double
        var g: Double
        var b: Double
    }

    /// Simulates an interpolation engine that warms the whole frame while
    /// leaving its luminance nearly unchanged.
    private final class RedCastEngine: FrameInterpolationEngine {
        let displayName = "Injected red cast"
        let sourcePixelBufferAttributes: [String: Any]? = nil

        func startSession(width: Int, height: Int) async throws {}
        func endSession() {}

        func interpolate(previous: CVPixelBuffer, previousPTS: CMTime,
                         next: CVPixelBuffer, nextPTS: CMTime,
                         phases: [Float]) async throws -> [CVPixelBuffer] {
            let width = CVPixelBufferGetWidth(previous)
            let height = CVPixelBufferGetHeight(previous)
            CVPixelBufferLockBaseAddress(previous, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(previous, .readOnly) }
            let source = try #require(CVPixelBufferGetBaseAddress(previous)?.assumingMemoryBound(to: UInt8.self))
            let sourceStride = CVPixelBufferGetBytesPerRow(previous)
            return try phases.map { _ in
                var pixelBuffer: CVPixelBuffer?
                let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
                #expect(status == kCVReturnSuccess)
                let buffer = try #require(pixelBuffer)
                CVPixelBufferLockBaseAddress(buffer, [])
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                let destination = try #require(CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self))
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<height {
                    for x in 0..<width {
                        let input = source + y * sourceStride + x * 4
                        let output = destination + y * stride + x * 4
                        output[0] = input[0]
                        output[1] = UInt8(clamping: Int(input[1]) - 24)
                        output[2] = UInt8(clamping: Int(input[2]) + 47)
                        output[3] = 255
                    }
                }
                return buffer
            }
        }
    }

    private let colors: [(UInt8, UInt8, UInt8)] = [
        (190, 65, 40), (115, 115, 115), (40, 75, 195),
    ]

    private func failure(_ message: String) -> NSError {
        NSError(domain: "ExportIntegrityTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Three broad color panels make both a wrong crop and a chroma shift
    /// measurable. The neutral center reveals a warm cast independently of
    /// any expected chroma change caused by reframing a real-world image.
    private func makeClip(rotation: Int = 0, frameCount: Int = 18,
                          colorMetadata: VideoColorMetadata = .rec709,
                          ambientEnvironment: Data? = nil) async throws -> URL {
        let size = CGSize(width: 640, height: 360)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("crop-integrity-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var finished = false
        defer {
            if !finished {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
            }
        }
        let pixelFormat = colorMetadata.isHDR
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        var settings: [String: Any] = [
            AVVideoCodecKey: colorMetadata.isHDR ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: colorMetadata.writerProperties,
        ]
        if colorMetadata.isHDR {
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        switch rotation {
        case 90: input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        case 180: input.transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 640, ty: 360)
        case 270: input.transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 640)
        default: break
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
            ])
        guard writer.canAdd(input) else { throw failure("Test writer refused video") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failure("Test writer failed") }
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<frameCount {
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < deadline else {
                    throw writer.error ?? failure("Test writer stalled")
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard let pool = adaptor.pixelBufferPool else { throw failure("Missing test buffer pool") }
            var optionalBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &optionalBuffer)
            guard let buffer = optionalBuffer else { throw failure("Test buffer allocation failed") }
            colorMetadata.apply(to: buffer)
            if let ambientEnvironment {
                CVBufferSetAttachment(buffer, kCVImageBufferAmbientViewingEnvironmentKey,
                                      ambientEnvironment as CFData, .shouldPropagate)
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            if colorMetadata.isHDR {
                // Real 10-bit HLG samples; do not manufacture an HDR fixture by
                // merely relabelling BGRA bytes. Values use x420's high 10 bits.
                if let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
                    let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
                    for y in 0..<360 {
                        let row = luma.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt16.self)
                        for x in 0..<640 { row[x] = UInt16(256 + min(2, x * 3 / 640) * 256) << 6 }
                    }
                }
                if let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
                    let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
                    for y in 0..<180 {
                        let row = chroma.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt16.self)
                        for x in 0..<640 { row[x] = UInt16(512) << 6 }
                    }
                }
            } else if let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
                for y in 0..<360 {
                    for x in 0..<640 {
                        let color = colors[min(2, x * 3 / 640)]
                        let pixel = base + y * stride + x * 4
                        pixel[0] = color.2; pixel[1] = color.1
                        pixel[2] = color.0; pixel[3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 60)) else {
                throw writer.error ?? failure("Test writer refused a frame")
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(frameCount), timescale: 60))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? failure("Incomplete test clip") }
        finished = true
        return url
    }

    private func sampleColor(_ url: URL, xFraction: Double = 0.5, frame: Int = 0) async throws -> RGB {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw failure("Missing output video")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? failure("Could not start decoding") }
        defer { reader.cancelReading() }
        for _ in 0..<frame {
            guard output.copyNextSampleBuffer() != nil else { throw failure("Missing test frame") }
        }
        guard let sample = output.copyNextSampleBuffer(),
              let buffer = CMSampleBufferGetImageBuffer(sample) else {
            throw reader.error ?? failure("Could not decode output frame")
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            throw failure("Missing decoded RGB pixels")
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let centerX = Int(Double(CVPixelBufferGetWidth(buffer)) * xFraction)
        let centerY = CVPixelBufferGetHeight(buffer) / 2
        var sum = RGB(r: 0, g: 0, b: 0)
        for y in (centerY - 4)..<(centerY + 4) {
            for x in (centerX - 4)..<(centerX + 4) {
                let pixel = base + y * stride + x * 4
                sum.r += Double(pixel[2]); sum.g += Double(pixel[1]); sum.b += Double(pixel[0])
            }
        }
        return RGB(r: sum.r / 64, g: sum.g / 64, b: sum.b / 64)
    }

    @Test("Crop preserves the selected content, color, duration and frame count",
          arguments: [0, 90, 180, 270])
    func cropIntegrity(rotation: Int) async throws {
        let source = try await makeClip(rotation: rotation)
        defer { try? FileManager.default.removeItem(at: source) }
        let sideways = rotation == 90 || rotation == 270
        for position in [0.0, 0.5, 1.0] {
            let center = sideways ? CGPoint(x: 0.5, y: position) : CGPoint(x: position, y: 0.5)
            let reframed = try await ClipReframer.reframe(
                source: source, outputFormat: sideways ? .landscape : .portrait,
                cropToFill: true, cropCenter: center)
            let output = try #require(reframed, "A change of aspect must produce a reframed file")
            defer { try? FileManager.default.removeItem(at: output) }
            let actual = try await sampleColor(output)
            let reverse = rotation == 180 || rotation == 270
            let referenceX = 0.1 + (reverse ? 1 - position : position) * 0.8
            let reference = try await sampleColor(source, xFraction: referenceX)
            #expect(abs(actual.r - reference.r) < 8, "Red changed after crop: \(actual.r) vs \(reference.r)")
            #expect(abs(actual.g - reference.g) < 8, "Green changed after crop")
            #expect(abs(actual.b - reference.b) < 8, "Blue changed after crop")
            if position == 0.5 {
                #expect(abs(actual.r - actual.g) < 5 && abs(actual.r - actual.b) < 5,
                        "The neutral patch acquired a color cast")
            }
            let verified = try await VideoRenderPipeline.verify(outputURL: output)
            #expect(verified.frameCount == 18)
            #expect(abs(verified.duration - 0.3) < 1.0 / 60.0)
            let asset = AVURLAsset(url: output)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try #require(tracks.first)
            let (size, transform, rate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            let oriented = CGRect(origin: .zero, size: size).applying(transform).size
            #expect(sideways ? oriented.width > oriented.height : oriented.height > oriented.width)
            let aspect = oriented.width / oriented.height
            #expect(abs(aspect - (sideways ? 16.0 / 9.0 : 9.0 / 16.0)) < 0.01)
            #expect(abs(rate - 60) < 0.1)
        }
    }

    @Test("Sustained red casts are removed before encoding even after the correction budget")
    func persistentRedCastDoesNotReachExport() async throws {
        let source = try await makeClip()
        defer { try? FileManager.default.removeItem(at: source) }
        let job = RenderJob(
            sourceURL: source,
            sourceRange: CMTimeRange(start: .zero, duration: CMTime(value: 9, timescale: 60)),
            finalDuration: ExactDuration(centiseconds: 30), speed: .half, fps: 60,
            codec: "h264", outputFilename: "red-cast-\(UUID().uuidString).mov", colorimetry: "sdr")
        let result = try await VideoRenderPipeline.render(job: job, makeEngine: { _, _ in RedCastEngine() }) { _ in }
        defer { try? FileManager.default.removeItem(at: result.outputURL) }
        #expect(result.engineName == "Injected red cast")
        #expect(result.correctedFrames > 4)
        #expect(result.frameCount == 18)
        let reference = try await sampleColor(source)
        for frame in 0..<result.frameCount {
            let output = try await sampleColor(result.outputURL, frame: frame)
            #expect(abs(output.r - reference.r) < 8, "Unexpected red shift in frame \(frame)")
            #expect(abs(output.g - reference.g) < 8)
            #expect(abs(output.b - reference.b) < 8)
        }
    }

    @Test("Matching aspect avoids a second generation of encoding")
    func matchingAspectIsNoOp() async throws {
        let source = try await makeClip()
        defer { try? FileManager.default.removeItem(at: source) }
        let output = try await ClipReframer.reframe(
            source: source, outputFormat: .landscape, cropToFill: true,
            cropCenter: CGPoint(x: 0, y: 1))
        #expect(output == nil, "Out-of-date crop offsets should clamp to the full source")
    }

    private func metadata(_ url: URL) async throws -> VideoColorMetadata {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        return VideoColorMetadata(formatDescriptions: try await track.load(.formatDescriptions))
    }

    private func tenBitCenter(_ url: URL) async throws -> (y: Double, cb: Double, cr: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        ])
        reader.add(output)
        guard reader.startReading(), let sample = output.copyNextSampleBuffer(),
              let buffer = CMSampleBufferGetImageBuffer(sample) else {
            throw reader.error ?? failure("Could not decode the HDR fixture in ten bits")
        }
        defer { reader.cancelReading() }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
            throw failure("Missing HDR planes")
        }
        let centerX = CVPixelBufferGetWidth(buffer) / 2
        let centerY = CVPixelBufferGetHeight(buffer) / 2
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        var ySum = 0.0, cbSum = 0.0, crSum = 0.0
        for y in (centerY - 4)..<(centerY + 4) {
            let yRow = yBase.advanced(by: y * yStride).assumingMemoryBound(to: UInt16.self)
            let uvRow = uvBase.advanced(by: (y / 2) * uvStride).assumingMemoryBound(to: UInt16.self)
            for x in (centerX - 4)..<(centerX + 4) {
                ySum += Double(yRow[x] >> 6)
                cbSum += Double(uvRow[(x / 2) * 2] >> 6)
                crSum += Double(uvRow[(x / 2) * 2 + 1] >> 6)
            }
        }
        return (ySum / 64, cbSum / 64, crSum / 64)
    }

    @Test("Ten-bit HLG stays HDR and neutral through render and portrait crop")
    func hlgSurvivesBothPasses() async throws {
        let hlg = VideoColorMetadata(primaries: AVVideoColorPrimaries_ITU_R_2020,
                                    transferFunction: AVVideoTransferFunction_ITU_R_2100_HLG,
                                    yCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_2020)
        // 314 lux and D65 chromaticity, the nominal environment on iPhone HDR.
        let ambientEnvironment = Data([0x00, 0x2F, 0xE9, 0xA0, 0x3D, 0x13, 0x40, 0x42])
        let source = try await makeClip(colorMetadata: hlg, ambientEnvironment: ambientEnvironment)
        defer { try? FileManager.default.removeItem(at: source) }
        let sourceMetadata = try await metadata(source)
        let sourceAsset = AVURLAsset(url: source)
        let sourceTrack = try #require(try await sourceAsset.loadTracks(withMediaType: .video).first)
        let sourceEnvironment = VideoColorMetadata.ambientViewingEnvironment(
            in: try await sourceTrack.load(.formatDescriptions))
        #expect(sourceEnvironment == ambientEnvironment)
        #expect(sourceMetadata == hlg)
        let job = RenderJob(
            sourceURL: source,
            sourceRange: CMTimeRange(start: .zero, duration: CMTime(value: 9, timescale: 60)),
            finalDuration: ExactDuration(centiseconds: 30), speed: .half,
            fps: 60, codec: "h264", outputFilename: "hlg-integrity-\(UUID().uuidString).mov",
            colorimetry: "hlg", forceFastEngine: true)
        let result = try await VideoRenderPipeline.render(job: job) { _ in }
        defer { try? FileManager.default.removeItem(at: result.outputURL) }
        #expect(result.codec == "hevc")
        let renderedMetadata = try await metadata(result.outputURL)
        #expect(renderedMetadata == hlg)
        let renderedAsset = AVURLAsset(url: result.outputURL)
        let outputTrack = try #require(try await renderedAsset.loadTracks(withMediaType: .video).first)
        let renderedEnvironment = VideoColorMetadata.ambientViewingEnvironment(
            in: try await outputTrack.load(.formatDescriptions))
        #expect(renderedEnvironment == sourceEnvironment)
        let cropped = try await ClipReframer.reframe(source: result.outputURL,
            outputFormat: .portrait, cropToFill: true, cropCenter: CropGeometry.centered)
        let output = try #require(cropped)
        defer { try? FileManager.default.removeItem(at: output) }
        let croppedMetadata = try await metadata(output)
        #expect(croppedMetadata == hlg)
        let reference = try await tenBitCenter(source)
        let actual = try await tenBitCenter(output)
        #expect(abs(actual.y - reference.y) < 16, "HLG luminance changed through the export")
        #expect(abs(actual.cb - reference.cb) < 8)
        #expect(abs(actual.cr - reference.cr) < 8)
        #expect(abs(actual.cb - 512) < 8 && abs(actual.cr - 512) < 8,
                "The neutral HLG patch acquired a color cast")
        let verified = try await VideoRenderPipeline.verify(outputURL: output)
        #expect(verified.frameCount == 18)
        #expect(abs(verified.duration - 0.3) < 1.0 / 60.0)
    }

    @Test("SDR P3 primaries and a 601 matrix survive rendering and portrait crop",
          arguments: [false, true])
    func non709SDRSurvivesBothPasses(useP3: Bool) async throws {
        let declared = VideoColorMetadata(
            primaries: useP3 ? AVVideoColorPrimaries_P3_D65 : AVVideoColorPrimaries_ITU_R_709_2,
            transferFunction: AVVideoTransferFunction_ITU_R_709_2,
            yCbCrMatrix: useP3 ? AVVideoYCbCrMatrix_ITU_R_709_2 : AVVideoYCbCrMatrix_ITU_R_601_4)
        let source = try await makeClip(colorMetadata: declared)
        defer { try? FileManager.default.removeItem(at: source) }
        let sourceMetadata = try await metadata(source)
        #expect(sourceMetadata == declared, "The test source must actually contain the requested color tags")
        let job = RenderJob(
            sourceURL: source,
            sourceRange: CMTimeRange(start: .zero, duration: CMTime(value: 18, timescale: 60)),
            finalDuration: ExactDuration(centiseconds: 30),
            speed: RationalSpeed(numerator: 1, denominator: 1), fps: 60, codec: "h264",
            outputFilename: "color-integrity-\(UUID().uuidString).mov", colorimetry: "sdr",
            forceFastEngine: true)
        let result = try await VideoRenderPipeline.render(job: job) { _ in }
        defer { try? FileManager.default.removeItem(at: result.outputURL) }
        let renderedMetadata = try await metadata(result.outputURL)
        #expect(renderedMetadata == sourceMetadata, "SDR must not imply replacing the source's primaries/matrix")
        let cropped = try await ClipReframer.reframe(
            source: result.outputURL, outputFormat: .portrait,
            cropToFill: true, cropCenter: CGPoint(x: 0, y: 0.5))
        let output = try #require(cropped)
        defer { try? FileManager.default.removeItem(at: output) }
        let croppedMetadata = try await metadata(output)
        #expect(croppedMetadata == sourceMetadata)
        let reference = try await sampleColor(source, xFraction: 0.1)
        let actual = try await sampleColor(output)
        #expect(abs(actual.r - reference.r) < 10)
        #expect(abs(actual.g - reference.g) < 10)
        #expect(abs(actual.b - reference.b) < 10)
    }

    @Test("Missing media is an export error, never a no-op success")
    func missingSourceThrows() async {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString).mov")
        do {
            _ = try await ClipReframer.reframe(source: missing, outputFormat: .portrait,
                                              cropToFill: true, cropCenter: CropGeometry.centered)
            Issue.record("Missing source was silently accepted")
        } catch { }
    }

    @Test("A cancelled crop must not be interpreted as a no-op success")
    func cancellationIsPreserved() async throws {
        let source = try await makeClip()
        defer { try? FileManager.default.removeItem(at: source) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ClipReframer.reframe(source: source, outputFormat: .portrait,
                                                  cropToFill: true, cropCenter: CropGeometry.centered)
        }
        do {
            _ = try await task.value
            Issue.record("Cancelled crop returned normally")
        } catch is CancellationError {
        } catch {
            Issue.record("Cancellation became an ordinary export failure: \(error)")
        }
    }
}
