//
//  MontageUpscaler.swift
//  ClipFlow
//
//  SURÉCHANTILLONNAGE du montage : seconde passe qui agrandit l'image avec un
//  filtre Lanczos et redessine les incrustations à la taille finale.
//
//  POURQUOI UNE SECONDE PASSE, et non un compositeur sur mesure. Recadrer une
//  source 1080p en 9:16 donne une zone de 608 × 1080 pixels ; la porter en 4K
//  vertical, c'est l'agrandir 3,5 fois. L'agrandissement interne d'AVFoundation
//  est bilinéaire : c'est ce qui donne cet aspect mou. Choisir le filtre
//  imposerait d'écrire un `AVVideoCompositing`, donc de réimplémenter à la main
//  l'orientation, le recadrage et le centrage de chaque clip — tout le chemin
//  de cadrage, qu'on ne touche pas à la légère.
//
//  À la place : la composition rend à sa taille NATIVE (aucun agrandissement,
//  aucun pixel inventé), puis cette passe agrandit une fois, proprement, et
//  dessine les incrustations PAR-DESSUS l'image déjà agrandie. Elles sont donc
//  nettes à 4K au lieu d'être agrandies avec le reste.
//
//  Lanczos et non un modèle d'apprentissage : le filtre interpole, il
//  n'invente rien. C'est la même règle que pour le flux optique, désactivé
//  parce qu'il fabriquait des pixels qu'aucun détecteur ne rattrapait — un
//  agrandissement qui hallucine du détail est un artefact qui s'ignore.
//

import Foundation
import AVFoundation
import CoreImage
import CoreVideo
import CoreGraphics
import VideoToolbox
import UIKit

enum MontageUpscalerError: Error, LocalizedError {
    case readerFailed(String)
    case writerFailed(String)
    case noVideoTrack

    var errorDescription: String? {
        switch self {
        case .readerFailed(let d): return "Lecture du montage impossible : \(d)"
        case .writerFailed(let d): return "Écriture du montage agrandi impossible : \(d)"
        case .noVideoTrack: return "Le montage rendu n'a pas de piste vidéo."
        }
    }
}

enum MontageUpscaler {

    /// Faut-il agrandir ? Sous ce facteur, le gain ne vaut pas une seconde
    /// passe d'encodage complète.
    static let minimumUsefulFactor: Double = 1.15

    /// Agrandit `source` à `targetSize` et y incruste les calques.
    ///
    /// - `overlays` : positions en FRACTIONS, donc valables à n'importe quelle
    ///   taille — c'est ce qui permet de les dessiner ici, à la définition
    ///   finale, plutôt que de les laisser subir l'agrandissement.
    static func upscale(source: URL,
                        to targetSize: CGSize,
                        overlays: [ResolvedOverlay],
                        frameRate: Int32,
                        onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        do {
            return try await writeFrames(source: source, to: targetSize, overlays: overlays,
                                         frameRate: frameRate, onProgress: onProgress)
        } catch MontageUpscalerError.writerFailed(let reason) {
            try Task.checkCancellation()
            do {
                return try await systemExport(source: source, to: targetSize, overlays: overlays,
                                              frameRate: frameRate, onProgress: onProgress)
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                throw MontageUpscalerError.writerFailed(
                    "encodage initial : \(reason) ; reprise système : \(diagnostic(error))")
            }
        }
    }

    private static func diagnostic(_ error: Error) -> String {
        let ns = error as NSError
        let cause = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map {
            " (\($0.domain) \($0.code))"
        } ?? ""
        return "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]\(cause)"
    }

    /// The intermediate already contains the complete timeline and soundtrack.
    /// Use the system-selected HEVC configuration if the custom writer fails.
    static func systemExport(source: URL, to size: CGSize, overlays: [ResolvedOverlay],
                             frameRate: Int32,
                             onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw MontageUpscalerError.noVideoTrack
        }
        let color = VideoColorMetadata(formatDescriptions: try await track.load(.formatDescriptions))
        let cache = OverlayImageCache(overlays: overlays, size: size, color: color)
        let context = CIContext(options: [.cacheIntermediates: false, .workingFormat: CIFormat.RGBAh,
                                          .workingColorSpace: OverlayImageCache.linearRGB])
        let video = AVMutableVideoComposition(asset: asset, applyingCIFiltersWithHandler: { request in
            let extent = request.sourceImage.extent
            let origin = CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            var image = request.sourceImage.transformed(by: origin)
            let scale = size.height / extent.height
            if extent.size != size {
                image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: scale, kCIInputAspectRatioKey: size.width / (extent.width * scale)
                ])
            }
            if let overlay = cache.image(at: request.compositionTime.seconds) {
                image = overlay.composited(over: image)
            }
            request.finish(with: image.cropped(to: CGRect(origin: .zero, size: size)), context: context)
        })
        video.renderSize = size
        video.frameDuration = CMTime(value: 1, timescale: frameRate)
        color.apply(to: video)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHEVCHighestQuality) else {
            throw MontageUpscalerError.writerFailed("session HEVC indisponible")
        }
        session.videoComposition = video
        let output = source.deletingLastPathComponent().appendingPathComponent("up-\(UUID()).mov")
        let progress = Task {
            for await state in session.states(updateInterval: 0.25) {
                if case .exporting(let value) = state { onProgress(min(0.99, value.fractionCompleted)) }
            }
        }
        defer { progress.cancel() }
        do {
            try await session.export(to: output, as: .mov)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        onProgress(1)
        return output
    }

    private static func writeFrames(source: URL, to targetSize: CGSize, overlays: [ResolvedOverlay],
                                    frameRate: Int32,
                                    onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw MontageUpscalerError.noVideoTrack
        }
        let duration = try await asset.load(.duration)
        let formatDescriptions = try await videoTrack.load(.formatDescriptions)
        let sourceColor = VideoColorMetadata(formatDescriptions: formatDescriptions)
        let ambientEnvironment = VideoColorMetadata.ambientViewingEnvironment(in: formatDescriptions)
        guard let sourceColorSpace = sourceColor.colorSpace else {
            throw MontageUpscalerError.readerFailed("espace colorimétrique non pris en charge")
        }
        // HDR must never be quantized to BGRA 8-bit and then labelled HLG/PQ.
        let pixelFormat = sourceColor.isHDR
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first

        let output = source.deletingLastPathComponent()
            .appendingPathComponent("up-" + source.lastPathComponent)
        try? FileManager.default.removeItem(at: output)

        // MARK: Lecture
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) }
        catch { throw MontageUpscalerError.readerFailed(error.localizedDescription) }

        var readerSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat, AVVideoAllowWideColorKey: true,
        ]
        if sourceColor.transferFunction == AVVideoTransferFunction_ITU_R_2100_HLG {
            // Use Dolby Vision 8.4's native HLG base for editing. Display
            // adjustments from the previous encode must not feed the next.
            readerSettings[AVVideoDecompressionPropertiesKey] = [
                kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata as String: false,
            ]
        }
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: readerSettings)
        videoOutput.alwaysCopiesSampleData = true
        guard reader.canAdd(videoOutput) else {
            throw MontageUpscalerError.readerFailed("sortie vidéo refusée")
        }
        reader.add(videoOutput)

        // LECTEUR AUDIO SÉPARÉ, et c'est délibéré. Un même AVAssetReader dont on
        // vide entièrement une sortie avant de toucher à l'autre se bloque :
        // il ne décode pas plus loin tant que toutes ses sorties n'avancent
        // pas. Deux lecteurs indépendants lisent le même fichier sans se gêner.
        var audioReader: AVAssetReader?
        var audioOutput: AVAssetReaderTrackOutput?
        if let audioTrack {
            let second = try AVAssetReader(asset: asset)
            let out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            guard second.canAdd(out) else {
                throw MontageUpscalerError.readerFailed("piste musicale refusée")
            }
            second.add(out)
            audioReader = second
            audioOutput = out
        }

        // MARK: Écriture
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: output, fileType: .mov) }
        catch { throw MontageUpscalerError.writerFailed(diagnostic(error)) }

        var completed = false
        defer {
            if !completed {
                if reader.status == .reading { reader.cancelReading() }
                if audioReader?.status == .reading { audioReader?.cancelReading() }
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: output)
            }
        }
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate(for: targetSize, fps: frameRate),
            AVVideoExpectedSourceFrameRateKey: Int(frameRate),
        ]
        if sourceColor.isHDR {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            if sourceColor.transferFunction == AVVideoTransferFunction_ITU_R_2100_HLG,
               ambientEnvironment != nil {
                // Scaling and overlays change the pixels used for Dolby Vision metadata.
                compression[kVTCompressionPropertyKey_HDRMetadataInsertionMode as String] =
                    kVTHDRMetadataInsertionMode_Auto as String
                compression[kVTCompressionPropertyKey_PreserveDynamicHDRMetadata as String] = false
            }
        }
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: Int(targetSize.width),
                AVVideoHeightKey: Int(targetSize.height),
                AVVideoCompressionPropertiesKey: compression,
                // FICHIER ÉTIQUETÉ COMME LA SOURCE. Sans ces clés, le .mov
                // sort sans description de couleur et le lecteur retombe sur
                // une convention. Avec une valeur choisie plutôt que lue, il
                // sort avec une description FAUSSE — bien pire.
                AVVideoColorPropertiesKey: sourceColor.writerProperties,
            ])
        videoInput.expectsMediaDataInRealTime = false
        videoInput.mediaTimeScale = try await videoTrack.load(.naturalTimeScale)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: Int(targetSize.width),
                kCVPixelBufferHeightKey as String: Int(targetSize.height),
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ])
        guard writer.canAdd(videoInput) else {
            throw MontageUpscalerError.writerFailed("entrée vidéo refusée")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let audioTrack, audioOutput != nil {
            let audioDescription = try await audioTrack.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioDescription)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else {
                throw MontageUpscalerError.writerFailed("piste musicale refusée")
            }
            writer.add(input)
            audioInput = input
        }

        guard reader.startReading() else {
            throw MontageUpscalerError.readerFailed(
                reader.error?.localizedDescription ?? "démarrage refusé")
        }
        if let audioReader, !audioReader.startReading() {
            throw MontageUpscalerError.readerFailed(
                audioReader.error?.localizedDescription ?? "démarrage audio refusé")
        }
        guard writer.startWriting() else {
            throw MontageUpscalerError.writerFailed(
                writer.error.map { diagnostic($0) } ?? "démarrage refusé")
        }
        writer.startSession(atSourceTime: .zero)

        // Render explicitly into the source's RGB space, and keep intermediate
        // precision above 8 bits for HDR (including composited overlays).
        var contextOptions: [CIContextOption: Any] = [.useSoftwareRenderer: false,
                                                     .cacheIntermediates: false,
                                                     .workingFormat: CIFormat.RGBAh]
        contextOptions[.workingColorSpace] = OverlayImageCache.linearRGB
        contextOptions[.outputColorSpace] = sourceColorSpace
        let context = CIContext(options: contextOptions)
        // AVAssetReader delivers wide-color RGB for SDR. Tell Core Image how
        // to interpret those samples even when the RGB buffer lacks an ICC
        // attachment. For HDR, retain the decoder's YCbCr attachments.
        let imageOptions: [CIImageOption: Any] = sourceColor.isHDR
            ? [.toneMapHDRtoSDR: false] : [.colorSpace: sourceColorSpace]
        let overlayCache = OverlayImageCache(overlays: overlays, size: targetSize, color: sourceColor)
        let total = max(duration.seconds, 0.001)

        // AVAssetWriter interleaves its inputs. Both consumers must run at
        // once: waiting for all video before providing any audio can deadlock
        // when video backpressure is waiting for the first audio packets.
        let end = WriterSessionEnd(writer: writer, duration: duration, inputs: audioInput == nil ? 1 : 2)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                let state = UpscaleState()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        let queue = DispatchQueue(label: "clipflow.upscale.video")
                        videoInput.requestMediaDataWhenReady(on: queue) {
                            while videoInput.isReadyForMoreMediaData {
                                let appended = autoreleasepool { () -> Bool in
                                    if state.isCancelled {
                                        reader.cancelReading()
                                        state.finish(cont, throwing: CancellationError())
                                        return false
                                    }
                                    guard let sample = videoOutput.copyNextSampleBuffer() else {
                                        // Fin de piste OU échec de lecture : seul le statut
                                        // du lecteur les distingue. Sans ce test, une
                                        // lecture interrompue rendait un fichier partiel
                                        // sans que rien ne le signale.
                                        if reader.status != .completed {
                                            state.finish(cont, throwing: MontageUpscalerError.readerFailed(
                                                reader.error?.localizedDescription ?? "lecture interrompue"))
                                        } else {
                                            state.finish(cont, throwing: nil) { end.finish(videoInput) }
                                        }
                                        return false
                                    }
                                    guard let buffer = CMSampleBufferGetImageBuffer(sample) else {
                                        state.finish(cont, throwing: MontageUpscalerError.readerFailed(
                                            "échantillon vidéo sans image"))
                                        return false
                                    }
                                    let time = CMSampleBufferGetPresentationTimeStamp(sample)

                                    var image = CIImage(cvPixelBuffer: buffer, options: imageOptions)
                                    // LANCZOS : le filtre d'agrandissement, et la seule
                                    // raison d'être de cette passe.
                                    let source = image.extent
                                    if source.width > 0, source.height > 0 {
                                        let scale = targetSize.height / source.height
                                        if abs(scale - 1) > 0.001,
                                           let filter = CIFilter(name: "CILanczosScaleTransform") {
                                            filter.setValue(image, forKey: kCIInputImageKey)
                                            filter.setValue(scale, forKey: kCIInputScaleKey)
                                            filter.setValue(targetSize.width / (source.width * scale),
                                                            forKey: kCIInputAspectRatioKey)
                                            if let scaled = filter.outputImage { image = scaled }
                                        }
                                    }
                                    // L'ORIGINE EST RAMENÉE À ZÉRO. `render(_:to:)` fait
                                    // correspondre l'origine de l'extent au coin du tampon :
                                    // un extent décalé d'une fraction de pixel après mise à
                                    // l'échelle décalerait toute l'image.
                                    if image.extent.origin != .zero {
                                        image = image.transformed(by: CGAffineTransform(
                                            translationX: -image.extent.origin.x,
                                            y: -image.extent.origin.y))
                                    }

                                    if let overlayImage = overlayCache.image(at: time.seconds) {
                                        image = overlayImage.composited(over: image)
                                    }

                                    guard let pool = adaptor.pixelBufferPool else {
                                        reader.cancelReading()
                                        state.finish(cont, throwing: MontageUpscalerError.writerFailed(
                                            "réserve de tampons indisponible"))
                                        return false
                                    }
                                    var out: CVPixelBuffer?
                                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                                    guard let outBuffer = out else {
                                        reader.cancelReading()
                                        state.finish(cont, throwing: MontageUpscalerError.writerFailed(
                                            "tampon de sortie indisponible"))
                                        return false
                                    }
                                    // ÉTIQUETTES RECOPIÉES DE LA SOURCE sur le tampon :
                                    // l'encodeur lit d'abord celles-ci, et un tampon nu le
                                    // laisse deviner. Elles disent la même chose que
                                    // l'espace du contexte et que les réglages de
                                    // l'écrivain — les trois s'accordent, sur la valeur
                                    // lue et non sur une valeur choisie.
                                    sourceColor.apply(to: outBuffer)
                                    context.render(image, to: outBuffer,
                                                   bounds: CGRect(origin: .zero, size: targetSize),
                                                   colorSpace: sourceColorSpace)
                                    if sourceColor.isHDR {
                                        VideoColorMetadata.copyAmbientViewingEnvironment(
                                            from: buffer, to: outBuffer, fallback: ambientEnvironment)
                                    }
                                    guard adaptor.append(outBuffer, withPresentationTime: time) else {
                                        reader.cancelReading()
                                        state.finish(cont, throwing: MontageUpscalerError.writerFailed(
                                            writer.error.map { diagnostic($0) } ?? "image refusée par l'écrivain"))
                                        return false
                                    }
                                    onProgress(min(0.99, time.seconds / total))
                                    return true
                                }
                                if !appended { return }
                            }
                        }
                        state.attach(cont, on: queue)
                    }
                } onCancel: {
                    state.cancel()
                }
            }
            if let audioInput, let audioOutput, let audioReader {
                group.addTask {
                    let audioState = UpscaleState()
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                            let queue = DispatchQueue(label: "clipflow.upscale.audio")
                            audioInput.requestMediaDataWhenReady(on: queue) {
                                while audioInput.isReadyForMoreMediaData {
                                    if audioState.isCancelled {
                                        audioReader.cancelReading()

                                        audioState.finish(cont, throwing: CancellationError())
                                        return
                                    }
                                    guard let sample = audioOutput.copyNextSampleBuffer() else {

                                        if audioReader.status == .completed {
                                            audioState.finish(cont, throwing: nil) { end.finish(audioInput) }
                                        } else {
                                            audioState.finish(cont, throwing: MontageUpscalerError.readerFailed(
                                                audioReader.error?.localizedDescription ?? "lecture de la musique interrompue"))
                                        }
                                        return
                                    }
                                    guard audioInput.append(sample) else {

                                        audioState.finish(cont, throwing: MontageUpscalerError.writerFailed(
                                            writer.error.map { diagnostic($0) } ?? "écriture de la musique refusée"))
                                        return
                                    }
                                }
                            }
                            audioState.attach(cont, on: queue)
                        }
                    } onCancel: {
                        audioState.cancel()
                    }
                }
            }
            // A failed writer can stop requesting media from both inputs. Surface
            // that failure even when neither readiness callback runs again.
            group.addTask {
                while true {
                    try await Task.sleep(for: .milliseconds(250))
                    if writer.status == .failed {
                        throw MontageUpscalerError.writerFailed(
                            writer.error.map { diagnostic($0) } ?? "session interrompue")
                    }
                }
            }
            defer { group.cancelAll() }
            for _ in 0..<(audioInput == nil ? 1 : 2) {
                _ = try await group.next()
            }
        }

        try Task.checkCancellation()
        guard writer.status == .writing else {
            throw MontageUpscalerError.writerFailed(
                writer.error.map { diagnostic($0) } ?? "session d'ecriture interrompue")
        }
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else {
            throw MontageUpscalerError.writerFailed(
                writer.error.map { diagnostic($0) } ?? "fichier incomplet")
        }
        completed = true
        onProgress(1)
        return output
    }

    /// Débit visé. Un 4K 60 i/s sous-alimenté fait apparaître des blocs dans
    /// les zones de mouvement, ce qui annulerait le bénéfice de l'agrandissement.
    private static func bitrate(for size: CGSize, fps: Int32) -> Int {
        let pixels = Double(size.width * size.height)
        let perPixelPerFrame = 0.09   // HEVC, contenu d'action
        return Int(pixels * Double(fps) * perPixelPerFrame)
    }
}

/// Set the original edit boundary before the last input can finalize its track.
private final class WriterSessionEnd: @unchecked Sendable {
    private let lock = NSLock()
    private let writer: AVAssetWriter
    private let duration: CMTime
    private var remaining: Int

    init(writer: AVAssetWriter, duration: CMTime, inputs: Int) {
        self.writer = writer
        self.duration = duration
        remaining = inputs
    }

    func finish(_ input: AVAssetWriterInput) {
        lock.lock()
        defer { lock.unlock() }
        remaining -= 1
        if remaining == 0 { writer.endSession(atSourceTime: duration) }
        input.markAsFinished()
    }
}

/// Reprise de continuation à UN SEUL COUP, et annulation lisible depuis une
/// file GCD.
///
/// `requestMediaDataWhenReady` rappelle son bloc autant de fois qu'il le faut,
/// et rien n'empêche deux chemins d'y conclure. Reprendre une
/// `CheckedContinuation` deux fois fait planter le programme, sans rattrapage
/// possible : le drapeau et le verrou sont la seule protection.
private final class UpscaleState: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var callbackQueue: DispatchQueue?

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Attach after registering the AVFoundation callback. Cancellation before
    /// registration is remembered, but cannot release the producer until its
    /// callback has been registered and its writer is safe to clean up.
    func attach(_ cont: CheckedContinuation<Void, Error>, on queue: DispatchQueue) {
        lock.lock()
        guard !resumed else { lock.unlock(); return }
        continuation = cont
        callbackQueue = queue
        let mustCancel = cancelled
        lock.unlock()
        if mustCancel {
            queue.async { self.finish(cont, throwing: CancellationError()) }
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let pending = continuation
        let queue = callbackQueue
        lock.unlock()
        // Do not rely on another readiness callback, but wait behind any active
        // render/append on the same serial queue before allowing writer cleanup.
        if let pending, let queue {
            queue.async { self.finish(pending, throwing: CancellationError()) }
        }
    }

    func finish(_ cont: CheckedContinuation<Void, Error>, throwing error: Error?,
                onSuccess: (() -> Void)? = nil) {
        lock.lock()
        guard !resumed else { lock.unlock(); return }
        resumed = true
        continuation = nil
        // Marking EOF and resuming are atomic relative to cancellation. An EOF
        // callback arriving after cancellation cannot touch a cancelled writer.
        if error == nil { onSuccess?() }
        lock.unlock()
        if let error { cont.resume(throwing: error) } else { cont.resume() }
    }

}

/// Incrustations rendues UNE FOIS par état de visibilité.
///
/// Les incrustations n'ont aucune animation — elles apparaissent, restent,
/// disparaissent. L'image composée ne change donc qu'aux bornes des portées,
/// c'est-à-dire quelques fois par montage : la redessiner à chaque image
/// coûterait des milliers de rendus de texte pour un résultat identique.
private final class OverlayImageCache: @unchecked Sendable {
    private let lock = NSLock()
    private let overlays: [ResolvedOverlay]
    private let size: CGSize
    private var cachedLayers: [Int] = []
    private var cachedImage: CIImage?

    static let linearRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let graphicsWhite: CGFloat

    init(overlays: [ResolvedOverlay], size: CGSize, color: VideoColorMetadata) {
        // BT.2408 diffuse graphics white, expressed in the output signal.
        // Convert once to the same linear space used for alpha compositing.
        let signal: CGFloat = color.transferFunction == AVVideoTransferFunction_ITU_R_2100_HLG ? 0.75 : 0.5807
        if color.isHDR, let space = color.colorSpace,
           let white = CGColor(colorSpace: space, components: [signal, signal, signal, 1]),
           let linear = white.converted(to: Self.linearRGB, intent: .relativeColorimetric, options: nil),
           let level = linear.components?.first, level.isFinite, level > 0 {
            graphicsWhite = level
        } else {
            graphicsWhite = 1
        }
        self.overlays = overlays.sorted { $0.stackOrder < $1.stackOrder }
        self.size = size
    }

    func image(at seconds: Double) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        let visible = overlays.filter { overlay in
            let start = overlay.start.seconds
            let end = start + overlay.duration.seconds
            return seconds >= start - 0.001 && seconds <= end + 0.001
        }
        let stack = visible.map(\.stackOrder)
        if stack != cachedLayers {
            cachedLayers = stack
            cachedImage = visible.isEmpty ? nil : render(visible)
        }
        // Keep only the current canvas. Long montages can have many
        // overlay windows, and each 4K canvas is large.
        return cachedImage
    }

    private func render(_ visible: [ResolvedOverlay]) -> CIImage? {
        let parent = CALayer()
        parent.frame = CGRect(origin: .zero, size: size)
        parent.isGeometryFlipped = false
        for overlay in visible {
            guard let layer = OverlayRenderer.makeLayer(overlay, renderSize: size) else { continue }
            // SEULE LA POSITION EST MIROITÉE, jamais le contenu.
            //
            // `OverlayRenderer.frame` place ses calques pour Core Animation,
            // dont l'origine est en BAS à gauche (d'où son `1 - centerY`).
            // `CALayer.render(in:)` dans un contexte UIGraphics dessine, lui,
            // depuis le HAUT — mais il dessine le contenu à l'endroit, c'est
            // l'idiome ordinaire de capture d'une vue.
            //
            // Retourner le CONTEXTE corrigeait bien la position, et miroitait
            // le contenu avec : un titre atterrissait au bon endroit, tête en
            // bas. Renverser le seul cadre remet chaque calque à sa place sans
            // toucher à ce qu'il dessine.
            layer.frame.origin.y = size.height - layer.frame.maxY
            // Aucune fenêtre de visibilité ici : la sélection par le temps est
            // déjà faite, et une animation Core Animation n'aurait aucun sens
            // dans un rendu hors ligne image par image.
            layer.opacity = Float(max(0, min(1, overlay.opacity)))
            parent.addSublayer(layer)
        }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        let uiImage = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            parent.render(in: ctx.cgContext)
        }
        guard let cgImage = uiImage.cgImage else { return nil }
        let image = CIImage(cgImage: cgImage)
        guard graphicsWhite != 1 else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: graphicsWhite, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: graphicsWhite, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: graphicsWhite, w: 0)
        ])
    }
}
