//
//  OverlayStore.swift
//  ClipFlow
//
//  Fichiers image des incrustations, et RÉSOLUTION des portées.
//
//  Les incrustations sont exprimées en RANGS DE CLIPS (« clips 4 à 12 »), pas
//  en secondes : c'est ainsi que l'utilisateur les pose, et surtout ça résiste
//  au déplacement de la fenêtre musicale — changer le départ du montage
//  décalerait toutes les secondes, pas les rangs.
//
//  La conversion en temps absolu se fait ICI, une seule fois, à partir du plan
//  de montage. L'aperçu et l'export consomment le même résultat : ce qu'on
//  voit est ce qu'on exporte.
//

import Foundation
import SwiftData
import CoreMedia
import UIKit

enum OverlayStoreError: Error, LocalizedError {
    case unreadableImage
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreadableImage:
            return "Cette image n'a pas pu être lue. Choisissez un PNG ou un JPEG — "
                + "un PNG à fond transparent donne le meilleur résultat pour un logo."
        case .copyFailed(let details):
            return "L'image n'a pas pu être enregistrée : \(details)"
        }
    }
}

enum OverlayStore {

    /// Dossier des images, créé UNE FOIS.
    ///
    /// C'était une propriété calculée qui créait le dossier à chaque accès :
    /// pendant un glissement, la résolution des portées le touchait des
    /// centaines de fois par seconde sur le fil principal.
    static let overlaysDirectory: URL = {
        let url = StorageManager.applicationSupportDirectory
            .appendingPathComponent("Overlays", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static func url(forImageNamed filename: String) -> URL {
        overlaysDirectory.appendingPathComponent(filename)
    }

    /// Enregistre une image choisie dans la photothèque ou dans Fichiers.
    ///
    /// Ré-encodée en PNG : la transparence est conservée (indispensable pour
    /// un logo), et on s'affranchit des formats exotiques (HEIC, TIFF) que la
    /// composition vidéo ne sait pas toujours lire.
    static func saveImage(_ image: UIImage) throws -> String {
        // ORIENTATION APLATIE DANS LES PIXELS. Le PNG n'a pas de champ
        // d'orientation : `pngData()` sérialise l'image brute et PERD
        // l'orientation EXIF. Un logo photographié en portrait était donc
        // stocké couché, définitivement. Redessiner l'image la remet d'aplomb.
        //
        // ÉCHELLE FORCÉE À 1, et c'est capital. Sans format explicite, le
        // rendu prend l'échelle de l'écran — 3 sur un iPhone : le bitmap
        // alloué faisait neuf fois la surface de l'image, sur le fil
        // principal, et le PNG écrit sur disque autant. Une photo de 12 Mpx
        // devenait un bitmap de plusieurs centaines de mégaoctets.
        let pixels = CGSize(width: image.size.width * image.scale,
                            height: image.size.height * image.scale)
        // Plafond : au-delà de la largeur de rendu d'un montage, ces pixels
        // sont perdus à la composition.
        let factor = min(1, 2048 / max(pixels.width, pixels.height, 1))
        let target = CGSize(width: max(1, (pixels.width * factor).rounded()),
                            height: max(1, (pixels.height * factor).rounded()))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.preferredRange = .standard
        format.opaque = false // la transparence d'un logo doit survivre
        let upright = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let data = upright.pngData() else { throw OverlayStoreError.unreadableImage }
        let filename = UUID().uuidString + ".png"
        do {
            try data.write(to: url(forImageNamed: filename), options: .atomic)
        } catch {
            throw OverlayStoreError.copyFailed(error.localizedDescription)
        }
        return filename
    }

    /// Duplique un fichier image sous un nouveau nom, et le rend.
    ///
    /// Sert aux préréglages : chaque propriétaire — projet ou préréglage — a
    /// SA copie. Partager un fichier obligerait à compter les références, et
    /// une erreur de comptage se paierait en images disparues sans un mot.
    /// Rend `nil` si la source est introuvable, pour que l'appelant enregistre
    /// une incrustation sans image plutôt qu'un renvoi vers le vide.
    static func duplicateImage(filename: String) -> String? {
        let source = url(forImageNamed: filename)
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }
        let copy = UUID().uuidString + "." + (source.pathExtension.isEmpty
                                              ? "png" : source.pathExtension)
        do {
            try FileManager.default.copyItem(at: source, to: url(forImageNamed: copy))
            return copy
        } catch {
            return nil
        }
    }

    /// Efface les PNG que plus personne ne référence.
    ///
    /// Poser un préréglage remplace les calques d'un projet sans toucher à
    /// leurs fichiers : effacer l'original au moment du remplacement pouvait
    /// détruire la seule copie si la duplication vers le filet avait échoué —
    /// disque plein, fichier déjà manquant — et cela se serait fait en silence.
    /// On préfère laisser des orphelins et les ramasser ici, au lancement,
    /// quand rien n'est en cours : un peu d'espace perdu se rattrape, une image
    /// perdue non.
    ///
    /// - Returns: le nombre de fichiers effacés.
    @discardableResult
    @MainActor
    static func pruneUnreferencedImages(context: ModelContext) -> Int {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: overlaysDirectory, includingPropertiesForKeys: nil) else { return 0 }

        // LES DEUX LECTURES DOIVENT RÉUSSIR. Une seule qui échoue et la moitié
        // des fichiers paraîtrait orpheline : si la lecture des entrées de
        // préréglage tombe alors que celle des calques rend une base vide, on
        // effacerait toutes les images de tous les préréglages. Un balayage ne
        // se fait que sur un inventaire COMPLET.
        guard let layers = try? context.fetch(FetchDescriptor<OverlayLayer>()),
              let entries = try? context.fetch(FetchDescriptor<OverlayPresetEntry>())
        else { return 0 }

        var referenced = Set<String>()
        for layer in layers {
            if let name = layer.imageFilename { referenced.insert(name) }
        }
        for entry in entries {
            if let name = entry.imageFilename { referenced.insert(name) }
        }

        var removed = 0
        for url in files where !referenced.contains(url.lastPathComponent) {
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    static func deleteImage(filename: String) {
        try? FileManager.default.removeItem(at: url(forImageNamed: filename))
    }

    // MARK: - Résolution des portées

    /// Convertit les incrustations d'un projet en plages de temps absolues.
    ///
    /// - `placements` : les clips réellement posés, dans l'ordre du montage.
    ///   Les rangs des incrustations désignent CES clips-là — pas les passages
    ///   du projet, dont certains ont pu être écartés faute de rush assez long.
    /// - `totalDuration` : fin du montage, pour les incrustations qui couvrent
    ///   toute la vidéo.
    static func resolve(_ layers: [OverlayLayer],
                        placements: [MontagePlacement],
                        totalDuration: CMTime) -> [ResolvedOverlay] {
        guard !placements.isEmpty else { return [] }
        let lastIndex = placements.count - 1

        return layers
            .sorted { $0.stackOrder < $1.stackOrder }
            .compactMap { layer -> ResolvedOverlay? in
                // Un texte vide ou une image manquante ne produisent rien —
                // plutôt que d'incruster un rectangle invisible.
                switch layer.kind {
                case .text where layer.text.trimmingCharacters(in: .whitespaces).isEmpty:
                    return nil
                case .image where layer.imageURL == nil:
                    return nil
                default:
                    break
                }

                let start: CMTime
                let duration: CMTime
                if layer.spansWholeMontage {
                    start = .zero
                    duration = totalDuration
                } else {
                    // Rangs BORNÉS au montage réel : un clip écarté peut avoir
                    // raccourci la liste depuis que l'incrustation a été posée.
                    let first = min(max(0, layer.firstClipIndex), lastIndex)
                    let last = min(max(first, layer.lastClipIndex), lastIndex)
                    start = placements[first].timelineStart
                    let end = CMTimeAdd(placements[last].timelineStart,
                                        placements[last].timelineDuration)
                    duration = CMTimeSubtract(end, start)
                }
                guard CMTimeCompare(duration, .zero) > 0 else { return nil }

                return ResolvedOverlay(
                    kind: layer.kind,
                    text: layer.text,
                    imageURL: layer.imageURL,
                    centerX: layer.centerX,
                    centerY: layer.centerY,
                    opacity: layer.opacity,
                    relativeWidth: layer.relativeWidth,
                    start: start,
                    duration: duration,
                    stackOrder: layer.stackOrder
                )
            }
    }
}
