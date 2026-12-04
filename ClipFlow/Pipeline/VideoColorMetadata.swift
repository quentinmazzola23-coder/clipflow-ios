import Foundation
import AVFoundation
import CoreVideo
import CoreGraphics

/// Keep the three independent color characteristics together. "SDR" describes
/// dynamic range; it does not imply Rec.709 primaries or a Rec.709 YCbCr matrix.
struct VideoColorMetadata: Hashable, Sendable {
    var primaries: String
    var transferFunction: String
    var yCbCrMatrix: String

    static let rec709 = VideoColorMetadata(
        primaries: AVVideoColorPrimaries_ITU_R_709_2,
        transferFunction: AVVideoTransferFunction_ITU_R_709_2,
        yCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_709_2
    )

    init(primaries: String, transferFunction: String, yCbCrMatrix: String) {
        self.primaries = primaries
        self.transferFunction = transferFunction
        self.yCbCrMatrix = yCbCrMatrix
    }

    init(formatDescriptions: [CMFormatDescription], fallback: VideoColorMetadata = .rec709) {
        let description = formatDescriptions.first
        func value(_ key: CFString) -> String? {
            guard let description else { return nil }
            return CMFormatDescriptionGetExtension(description, extensionKey: key) as? String
        }
        primaries = value(kCMFormatDescriptionExtension_ColorPrimaries) ?? fallback.primaries
        transferFunction = value(kCMFormatDescriptionExtension_TransferFunction) ?? fallback.transferFunction
        yCbCrMatrix = value(kCMFormatDescriptionExtension_YCbCrMatrix) ?? fallback.yCbCrMatrix
    }

    /// Return a track-wide profile only when every format description actually
    /// declares all three components and agrees with the others.
    static func declaredProfile(in descriptions: [CMFormatDescription]) -> VideoColorMetadata? {
        var common: VideoColorMetadata?
        for description in descriptions {
            func tag(_ key: CFString) -> String? {
                CMFormatDescriptionGetExtension(description, extensionKey: key) as? String
            }
            guard let p = tag(kCMFormatDescriptionExtension_ColorPrimaries),
                  let t = tag(kCMFormatDescriptionExtension_TransferFunction),
                  let m = tag(kCMFormatDescriptionExtension_YCbCrMatrix) else { return nil }
            let profile = VideoColorMetadata(primaries: p, transferFunction: t, yCbCrMatrix: m)
            if let common, common != profile { return nil }
            common = profile
        }
        return common
    }

    init(buffer: CVPixelBuffer, fallback: VideoColorMetadata = .rec709) {
        primaries = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String
            ?? fallback.primaries
        transferFunction = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
            ?? fallback.transferFunction
        yCbCrMatrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
            ?? fallback.yCbCrMatrix
    }

    var isHDR: Bool {
        transferFunction == AVVideoTransferFunction_ITU_R_2100_HLG
            || transferFunction == AVVideoTransferFunction_SMPTE_ST_2084_PQ
    }

    var writerProperties: [String: Any] {
        [AVVideoColorPrimariesKey: primaries,
         AVVideoTransferFunctionKey: transferFunction,
         AVVideoYCbCrMatrixKey: yCbCrMatrix]
    }

    func apply(to composition: AVMutableVideoComposition) {
        // AVFoundation converts source frames to this space before composition;
        // these are processing settings, not just new labels on existing pixels.
        composition.colorPrimaries = primaries
        composition.colorTransferFunction = transferFunction
        composition.colorYCbCrMatrix = yCbCrMatrix
    }

    func apply(to buffer: CVPixelBuffer) {
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries as CFString, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transferFunction as CFString, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, yCbCrMatrix as CFString, .shouldPropagate)
    }

    /// A mixed montage needs one output space. Preserve identical inputs, and
    /// use AVFoundation's HLG > PQ > SDR priority for different input spaces.
    static func compositionOutput(for inputs: [VideoColorMetadata]) -> VideoColorMetadata {
        guard let first = inputs.first else { return .rec709 }
        if inputs.allSatisfy({ $0 == first }) { return first }
        for transfer in [AVVideoTransferFunction_ITU_R_2100_HLG,
                         AVVideoTransferFunction_SMPTE_ST_2084_PQ] {
            if inputs.contains(where: { $0.transferFunction == transfer }) {
                return VideoColorMetadata(primaries: AVVideoColorPrimaries_ITU_R_2020,
                                          transferFunction: transfer,
                                          yCbCrMatrix: AVVideoYCbCrMatrix_ITU_R_2020)
            }
        }
        return .rec709
    }

    /// Apple camera HDR stores its viewing conditions in the track's amve atom.
    static func ambientViewingEnvironment(in descriptions: [CMFormatDescription]) -> Data? {
        guard let description = descriptions.first else { return nil }
        return CMFormatDescriptionGetExtension(
            description, extensionKey: kCMFormatDescriptionExtension_AmbientViewingEnvironment
        ) as? Data
    }

    static func copyAmbientViewingEnvironment(from source: CVPixelBuffer, to destination: CVPixelBuffer,
                                              fallback: Data?) {
        let key = kCVImageBufferAmbientViewingEnvironmentKey
        if let value = CVBufferCopyAttachment(source, key, nil) as? Data ?? fallback {
            CVBufferSetAttachment(destination, key, value as CFData, .shouldPropagate)
        } else if source !== destination {
            CVBufferRemoveAttachment(destination, key)
        }
    }

    var colorSpace: CGColorSpace? {
        let attachments: [CFString: Any] = [
            kCVImageBufferColorPrimariesKey: primaries,
            kCVImageBufferTransferFunctionKey: transferFunction,
            kCVImageBufferYCbCrMatrixKey: yCbCrMatrix,
        ]
        return CVImageBufferCreateColorSpaceFromAttachments(attachments as CFDictionary)?.takeRetainedValue()
    }
}
