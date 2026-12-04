import Testing
import Foundation
import AVFoundation
import CoreVideo
import CoreMedia
@testable import ClipFlowPipeline

struct VideoColorMetadataTests {
    private func description(_ color: VideoColorMetadata) throws -> CMFormatDescription {
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: color.primaries,
            kCMFormatDescriptionExtension_TransferFunction: color.transferFunction,
            kCMFormatDescriptionExtension_YCbCrMatrix: color.yCbCrMatrix,
        ]
        var result: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_HEVC,
            width: 640, height: 360, extensions: extensions as CFDictionary,
            formatDescriptionOut: &result)
        #expect(status == noErr)
        return try #require(result)
    }

    private func buffer() throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64,
                                        kCVPixelFormatType_32BGRA, nil, &result)
        #expect(status == kCVReturnSuccess)
        return try #require(result)
    }

    @Test func sdrDoesNotImply709PrimariesOrMatrix() throws {
        let original = VideoColorMetadata(
            primaries: kCVImageBufferColorPrimaries_P3_D65 as String,
            transferFunction: AVVideoTransferFunction_ITU_R_709_2,
            yCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        let profile = RenderColorProfile.resolve(colorimetry: "sdr", requestedCodec: "hevc",
                                               formatDescriptions: [try description(original)])
        #expect(profile.metadata == original)
        #expect(profile.bufferPrimaries == original.primaries)
        #expect(profile.bufferYCbCrMatrix == original.yCbCrMatrix)
        #expect(!profile.isHDR)
    }

    @Test func actualHDRTransferOverridesStaleImportedSDRLabel() throws {
        for transfer in [AVVideoTransferFunction_ITU_R_2100_HLG,
                         AVVideoTransferFunction_SMPTE_ST_2084_PQ] {
            let original = VideoColorMetadata(primaries: AVVideoColorPrimaries_ITU_R_2020,
                                              transferFunction: transfer,
                                              yCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_2020)
            let profile = RenderColorProfile.resolve(colorimetry: "sdr", requestedCodec: "h264",
                                                   formatDescriptions: [try description(original)])
            #expect(profile.metadata == original)
            #expect(profile.isHDR)
            #expect(profile.codec == "hevc")
            #expect(profile.readerPixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            #expect(profile.hevcProfileLevel != nil)
        }
    }

    @Test func actualSDRTransferOverridesStaleImportedHDRLabel() throws {
        let profile = RenderColorProfile.resolve(colorimetry: "hlg", requestedCodec: "h264",
                                               formatDescriptions: [try description(.rec709)])
        #expect(!profile.isHDR)
        #expect(profile.codec == "h264")
        #expect(profile.metadata == .rec709)
    }

    @Test func recycledBufferCannotKeepPreviousClipsColor() throws {
        let source = try buffer()
        let destination = try buffer()
        RenderColorProfile.resolve(colorimetry: "hlg", requestedCodec: "hevc")
            .metadata.apply(to: destination)
        var missing = 0
        VideoRenderPipeline.tagInterpolatedBuffer(destination, from: source, untagged: &missing)
        #expect(VideoColorMetadata(buffer: destination) == .rec709)
        #expect(missing == 1)
    }

    @Test func partialSourceTagsAreCompletedWithoutOverwritingTheirValues() throws {
        let source = try buffer()
        let destination = try buffer()
        CVBufferSetAttachment(source, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldNotPropagate)
        RenderColorProfile.resolve(colorimetry: "pq", requestedCodec: "hevc")
            .metadata.apply(to: destination)
        var missing = 0
        VideoRenderPipeline.tagInterpolatedBuffer(destination, from: source, untagged: &missing)
        let result = VideoColorMetadata(buffer: destination)
        #expect(result.yCbCrMatrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        #expect(result.primaries == AVVideoColorPrimaries_ITU_R_709_2)
        #expect(result.transferFunction == AVVideoTransferFunction_ITU_R_709_2)
        #expect(missing == 0)
    }

    @Test func homogeneousCompositionKeepsAllColorCharacteristics() {
        let p3 = VideoColorMetadata(primaries: kCVImageBufferColorPrimaries_P3_D65 as String,
                                   transferFunction: AVVideoTransferFunction_ITU_R_709_2,
                                   yCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_709_2)
        #expect(VideoColorMetadata.compositionOutput(for: [p3, p3]) == p3)
        let composition = AVMutableVideoComposition()
        p3.apply(to: composition)
        #expect(composition.colorPrimaries == p3.primaries)
        #expect(composition.colorTransferFunction == p3.transferFunction)
        #expect(composition.colorYCbCrMatrix == p3.yCbCrMatrix)
    }

    @Test func compositionReadsAllDescriptionsBeforeChoosingAProfile() throws {
        let sdr = try description(.rec709)
        let hlg = try description(RenderColorProfile.resolve(colorimetry: "hlg", requestedCodec: "hevc").metadata)
        var untagged: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC, width: 640, height: 360, extensions: nil,
            formatDescriptionOut: &untagged)
        try #require(status == noErr)
        let missing = try #require(untagged)
        #expect(VideoColorMetadata.declaredProfile(in: [sdr, sdr]) == .rec709)
        #expect(VideoColorMetadata.declaredProfile(in: [sdr, hlg]) == nil)
        #expect(VideoColorMetadata.declaredProfile(in: [hlg, missing]) == nil)
        #expect(VideoColorMetadata.declaredProfile(in: []) == nil)
    }

    @Test func mixedCompositionUsesHDRPriorityIndependentOfClipOrder() {
        let hlg = RenderColorProfile.resolve(colorimetry: "hlg", requestedCodec: "hevc").metadata
        let pq = RenderColorProfile.resolve(colorimetry: "pq", requestedCodec: "hevc").metadata
        #expect(VideoColorMetadata.compositionOutput(for: [.rec709, pq, hlg]) == hlg)
        #expect(VideoColorMetadata.compositionOutput(for: [hlg, .rec709, pq]) == hlg)
        #expect(VideoColorMetadata.compositionOutput(for: [.rec709, pq]) == pq)
    }

    @Test func commonSourceSpacesAreRepresentableByCoreImage() {
        for color in [VideoColorMetadata.rec709,
                      RenderColorProfile.resolve(colorimetry: "hlg", requestedCodec: "hevc").metadata,
                      RenderColorProfile.resolve(colorimetry: "pq", requestedCodec: "hevc").metadata] {
            #expect(color.colorSpace != nil)
        }
    }
}
