//
//  PhotoImporter.swift
//  ClipFlow
//
//  Importation depuis PhotosPicker :
//  - transfert par FICHIER (jamais de vidéo complète dans un Data) ;
//  - copie immédiate de l'URL temporaire vers un emplacement contrôlé ;
//  - extraction des métadonnées via AVAsset (asynchrone) ;
//  - progression individuelle et annulation par élément.
//

import Foundation
import SwiftUI
import PhotosUI
import AVFoundation
import Photos

/// Représentation fichier d'une vidéo issue de PhotosPicker.
/// `FileRepresentation` transfère un fichier sur disque — pas de chargement mémoire.
struct VideoFileTransfer: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { transfer in
            SentTransferredFile(transfer.url)
        } importing: { received in
            // L'URL reçue est temporaire : copie immédiate vers un emplacement
            // contrôlé par l'app. Nom unique pour éviter les collisions.
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: destination)
            StorageManager.excludeFromBackup(destination)
            return VideoFileTransfer(url: destination)
        }
    }
}

/// Métadonnées extraites d'un rush importé.
struct ImportedRushInfo: Sendable {
    var assetIdentifier: String?
    var originalFilename: String
    var captureDate: Date?
    var fileCreationDate: Date?
    var pickOrder: Int
    var localRelativePath: String
    var duration: CMTime
    var width: Int
    var height: Int
    var nominalFrameRate: Double
    var codec: String
    var rotationDegrees: Int
    var colorimetry: String
    var is10Bit: Bool
    var fileSizeBytes: Int64
}

enum ImportError: Error, LocalizedError {
    case transferFailed(String)
    case noVideoTrack
    case photosAccess
    case insufficientSpace

    var errorDescription: String? {
        switch self {
        case .transferFailed(let name):
            return "Transfert impossible pour « \(name) ». Si la vidéo est dans iCloud, ouvrez Photos pour la télécharger, puis réessayez."
        case .photosAccess:
            return "Pour reprendre, autorisez ClipFlow à lire les vidéos sélectionnées dans Réglages > Apps > ClipFlow > Photos."
        case .noVideoTrack:
            return "Aucune piste vidéo trouvée dans ce fichier."
        case .insufficientSpace:
            return "Espace disque insuffisant pour importer cette vidéo."
        }
    }
}

/// Progression d'importation, publiée élément par élément.
struct ImportProgress: Sendable {
    var completed: Int
    var total: Int
    var currentName: String
    var errors: [String]
    var currentFraction: Double = 0
}

final class PhotoImporter {
    @TaskLocal static var reportFraction: (@Sendable (Double) -> Void)?

    /// Le fichier temporaire n'est publié dans Sources qu'une fois complet.
    /// Son préfixe stable permet de le retrouver après un arrêt avant la sauvegarde SwiftData.
    static func importSingle(_ entry: PendingRush, item: PhotosPickerItem?) async throws -> ImportedRushInfo {
        try await importSingle(entry, item: item, fetchResource: copyViaPhotoKit)
    }

    static func importSingle(_ entry: PendingRush, item: PhotosPickerItem?,
                             fetchResource: (String) async throws -> URL) async throws -> ImportedRushInfo {
        let fm = FileManager.default
        let source: URL
        if let staged = try entry.stagedSource() {
            source = staged
        } else {
            var temporary: URL?
            let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if let item, let identifier = entry.assetID, access == .authorized || access == .limited {
                do { temporary = try await fetchResource(identifier) }
                catch is CancellationError { throw CancellationError() }
                catch { temporary = try? await item.loadTransferable(type: VideoFileTransfer.self)?.url }
            } else if let item {
                temporary = try? await item.loadTransferable(type: VideoFileTransfer.self)?.url
            }
            defer { if let temporary { try? fm.removeItem(at: temporary) } }
            try Task.checkCancellation()
            if temporary == nil {
                guard let identifier = entry.assetID else {
                    throw ImportError.transferFailed("vidéo \(entry.pickOrder + 1) sans identifiant Photos")
                }
                temporary = try await fetchResource(identifier)
            }
            guard let file = temporary else { throw ImportError.transferFailed("vidéo \(entry.pickOrder + 1)") }
            try Task.checkCancellation()
            source = entry.destination(extension: file.pathExtension)
            try fm.moveItem(at: file, to: source)
            StorageManager.excludeFromBackup(source)
        }
        var info: ImportedRushInfo
        do {
            info = try await extractMetadata(from: source, pickOrder: entry.pickOrder)
        } catch {
            if !Task.isCancelled { try? fm.removeItem(at: source) }
            throw error
        }
        info.assetIdentifier = entry.assetID
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if let id = entry.assetID, status == .authorized || status == .limited,
           let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject {
            info.captureDate = asset.creationDate
            if let resource = PHAssetResource.assetResources(for: asset).first(where: {
                $0.type == .fullSizeVideo || $0.type == .video
            }) {
                info.originalFilename = resource.originalFilename
            }
        }
        return info
    }

    /// Copie la vidéo depuis PhotoKit vers un emplacement contrôlé par l'app,
    /// en autorisant le téléchargement iCloud. Voie de secours quand
    /// `loadTransferable` échoue.
    ///
    /// `PHAssetResourceManager.writeData` écrit l'ORIGINAL sans réencodage —
    /// même garantie que le transfert par fichier du picker.
    private static func copyViaPhotoKit(assetIdentifier: String) async throws -> URL {
        var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if access == .notDetermined {
            access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        try Task.checkCancellation()
        guard access == .authorized || access == .limited else { throw ImportError.photosAccess }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil)
        guard let asset = fetch.firstObject else {
            if access == .limited { throw ImportError.photosAccess }
            throw ImportError.transferFailed(assetIdentifier)
        }
        let resources = PHAssetResource.assetResources(for: asset)
        // La ressource ÉDITÉE prime : c'est ce que l'utilisateur voit dans
        // Photos (recadrage, ralenti appliqué…). L'originale sert de repli.
        guard let resource = resources.first(where: { $0.type == .fullSizeVideo })
                ?? resources.first(where: { $0.type == .video }) else {
            throw ImportError.noVideoTrack
        }

        let ext = (resource.originalFilename as NSString).pathExtension
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext.isEmpty ? "mov" : ext)

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true   // télécharge depuis iCloud si besoin

        let report = reportFraction
        options.progressHandler = { value in report?(value) }
        do { try await PhotoResourceTransfer().write(resource, to: destination, options: options) }
        catch { try? FileManager.default.removeItem(at: destination); throw error }
        StorageManager.excludeFromBackup(destination)
        return destination
    }

    /// Extraction asynchrone des métadonnées — API `load(...)` moderne d'AVFoundation.
    static func extractMetadata(from url: URL, pickOrder: Int) async throws -> ImportedRushInfo {
        let asset = AVURLAsset(url: url)

        let duration = try await asset.load(.duration)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ImportError.noVideoTrack
        }
        let (naturalSize, transform, frameRate, formatDescriptions) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions
        )

        // Date de création dans les métadonnées du conteneur.
        var creationDate: Date?
        if let item = try await asset.load(.creationDate) {
            creationDate = try await item.load(.dateValue)
        }

        // Codec + colorimétrie depuis la description de format.
        var codec = "inconnu"
        var colorimetry = "sdr"
        var is10Bit = false
        if let format = formatDescriptions.first {
            let fourCC = CMFormatDescriptionGetMediaSubType(format)
            codec = fourCCString(fourCC)
            let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any]
            if let transferKey = extensions?[kCVImageBufferTransferFunctionKey as String] as? String {
                if transferKey == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
                    colorimetry = "hlg"
                } else if transferKey == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
                    colorimetry = "pq"
                } else {
                    colorimetry = "sdr"
                }
            }
            if codec.hasPrefix("hvc") || codec.hasPrefix("hev") {
                // Profil 10 bits détectable via les extensions de profil ; approximation
                // par la colorimétrie HDR — affiné sur appareil réel.
                is10Bit = (colorimetry != "sdr")
            }
        }

        // Rotation depuis preferredTransform.
        let angle = atan2(transform.b, transform.a) * 180 / .pi
        let rotation = (Int(round(angle)) % 360 + 360) % 360

        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let fsCreation = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate

        return ImportedRushInfo(
            assetIdentifier: nil,
            originalFilename: url.lastPathComponent,
            captureDate: nil,
            fileCreationDate: creationDate ?? fsCreation,
            pickOrder: pickOrder,
            localRelativePath: url.lastPathComponent,
            duration: duration,
            width: Int(abs(naturalSize.width)),
            height: Int(abs(naturalSize.height)),
            nominalFrameRate: Double(frameRate),
            codec: codec,
            rotationDegrees: rotation,
            colorimetry: colorimetry,
            is10Bit: is10Bit,
            fileSizeBytes: Int64(fileSize)
        )
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }
}
