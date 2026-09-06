//
//  MontageExportController.swift
//  ClipFlow
//
//  EXPORT DU MONTAGE — service PARTAGÉ, volontairement hors de la vue.
//
//  Pourquoi ce fichier existe. L'export vivait dans une `Task` non stockée de
//  MontageView, qui est présentée en `fullScreenCover` : fermer l'écran
//  détruisait la vue sans arrêter la tâche, et le rouvrir en recréait une
//  neuve dont TOUS les verrous repartaient à zéro. Trois dégâts mesurés :
//    - relancer un export visait le MÊME fichier de sortie que celui encore
//      en écriture — les deux sessions s'écrasaient ;
//    - changer de musique supprimait le fichier que la session lisait ;
//    - « Libérer l'espace » ne consultait que la file clip-par-clip et
//      arrachait les plages sources sous la session.
//  Dans les trois cas l'échec atterrissait dans l'état d'une vue morte :
//  l'utilisateur ne voyait RIEN et ne trouvait pas son montage dans Photos.
//
//  Ici l'état survit à la vue. Tous les gardes de suppression de l'app
//  consultent `isExporting` (voir MediaAvailabilityService, StorageView,
//  ProjectListView), et l'écran de montage n'est plus qu'un afficheur.
//
//  DEUX PROPRIÉTÉS SÉPARÉES, pas une structure unique : `progress` change
//  plusieurs fois par seconde, `isExporting` deux fois par export. Les
//  regrouper créerait une dépendance d'observation sur la progression dans
//  toute vue qui lit seulement l'état — le défaut qui faisait déjà se
//  reconstruire l'éditeur à chaque image rendue.
//

import Foundation
import SwiftUI
import SwiftData
import AVFoundation

@Observable
@MainActor
final class MontageExportController {

    static let shared = MontageExportController()

    /// Vrai pendant tout l'export. Change deux fois par export.
    private(set) var isExporting = false
    /// Avancement 0…1. Change plusieurs fois par seconde — À LIRE UNIQUEMENT
    /// dans une vue isolée (voir la note d'en-tête).
    private(set) var progress: Double = 0
    /// Nom du projet dont l'export tourne — pour que les gardes puissent dire
    /// CE QUI bloque, pas seulement « occupé ».
    private(set) var projectName: String?

    /// Résultat du dernier export terminé, consommé par l'écran de montage à
    /// sa réapparition : un export achevé pendant que l'écran était fermé
    /// doit quand même être annoncé.
    private(set) var lastOutcome: Outcome?
    /// Projet qui a lancé l'export dont `lastOutcome` rend compte — sans quoi
    /// un résultat non consommé serait annoncé par le premier écran de montage
    /// ouvert, fût-ce celui d'un autre projet.
    private(set) var lastOutcomeProject: String?
    /// Jeton qui change à chaque résultat. Observer `lastOutcome` directement
    /// raterait deux résultats identiques d'affilée (deux réussites).
    private(set) var lastOutcomeToken = UUID()

    enum Outcome: Equatable {
        case saved
        case failed(String)
        case cancelled
    }

    private var task: Task<Void, Never>?

    /// Part de la barre de progression revenant au lissage des clips a cadence
    /// basse. Sans ce partage, la barre atteindrait 100 % avant meme que la
    /// composition ne commence.
    private static let smoothingShare = 0.2

    private init() {}

    /// Lance l'export. Refuse si un export tourne déjà — deux sessions
    /// viseraient le même fichier de sortie.
    func start(plan: MontagePlan,
               sources: [Int: URL],
               crops: [Int: CGPoint] = [:],
               /// Clips à enfiler dans la file d'export UNE FOIS le montage
               /// enregistré. Vide = montage seul.
               clipsAfterwards: [PersistentIdentifier] = [],
               musicURL: URL,
               overlays: [ResolvedOverlay] = [],
               outputFormat: MontageOutputFormat = .auto,
               cropToFill: Bool = true,
               colorimetry: String = "inconnue",
               upscale: Bool = true,
               sourceOriented: CGSize = .zero,
               smoothing: [MontageSmoothingRequest] = [],
               onSmoothed: (([Int: String]) -> Void)? = nil,
               outputFilename: String,
               albumName: String?,
               projectName: String) {
        guard !isExporting else { return }
        isExporting = true
        progress = 0
        lastOutcome = nil
        self.projectName = projectName

        task = Task { [weak self] in
            do {
                // PHASE 0 — LISSAGE des clips à cadence basse.
                //
                // Elle précède la composition parce qu'elle CHANGE les fichiers
                // sources : le montage insère la version 60 i/s à la place de la
                // plage cachée. Le rendu de la fenêtre repart à zéro : les
                // points d'entrée doivent être rebasés avec l'URL, puis bornés
                // par la durée vidéo réellement produite.
                //
                // Un clip qui n'a pas pu être lissé garde simplement sa plage
                // d'origine : l'export continue.
                var sources = sources
                var plan = plan
                if !smoothing.isEmpty {
                    let produced = await MontageSmoothing.prepare(smoothing) { value in
                        Task { @MainActor in self?.progress = value * Self.smoothingShare }
                    }
                    var accepted: [Int: String] = [:]
                    for (clipID, filename) in produced {
                        let url = StorageManager.url(forCachedRangeRelativePath: filename)
                        let asset = AVURLAsset(url: url)
                        defer { withExtendedLifetime(asset) {} }
                        guard let request = smoothing.first(where: { $0.clipID == clipID }),
                              let tracks = try? await asset.loadTracks(withMediaType: .video),
                              let track = tracks.first,
                              let videoRange = try? await track.load(.timeRange),
                              let rebased = MontagePlanner.rebasingSource(in: plan, clipID: clipID,
                                  originalWindow: request.sourceRange,
                                  replacementVideoRange: videoRange) else {
                            // A failed/short cache must never replace a source
                            // that still covers the requested clip.
                            try? FileManager.default.removeItem(at: url)
                            continue
                        }
                        plan = rebased
                        sources[clipID] = url
                        accepted[clipID] = filename
                    }
                    // Mémorisation APRÈS coup, sur l'acteur principal : rendu
                    // une fois, réutilisé à tous les exports suivants.
                    if !accepted.isEmpty { onSmoothed?(accepted) }
                }

                // DEUX PASSES ou une seule ?
                //
                // Le suréchantillonnage ne vaut une seconde passe d'encodage
                // que s'il y a vraiment un agrandissement à faire : sur un
                // montage 4K qui sort en 4K sans recadrage, le facteur vaut 1
                // et la passe ne ferait que réencoder, plus lentement, pour un
                // résultat identique.
                let factor = outputFormat.upscaleFactor(sourceOriented: sourceOriented,
                                                        cropToFill: cropToFill)
                // GARDE-FOU HDR TENU ICI, et plus seulement dans la vue.
                //
                // L'agrandisseur travaille en 8 bits : un montage HLG ou PQ y
                // perdrait sa plage dynamique. Le commentaire de ce fichier
                // affirmait déjà que « le contrôleur renonce à la seconde
                // passe » pour eux — c'était faux, la condition vivait dans
                // l'écran de montage. Un second appelant, ou un remaniement de
                // la vue, aurait suffi à la perdre en silence.
                let twoPass = upscale && sourceOriented != .zero
                    && colorimetry == "sdr"
                    && factor >= MontageUpscaler.minimumUsefulFactor

                let montage = try await MontageComposer.build(
                    plan: plan, sources: sources, crops: crops, musicURL: musicURL,
                    // Les incrustations sont dessinées par la SECONDE passe,
                    // à la définition finale : les laisser ici les ferait
                    // agrandir avec l'image, donc flouter.
                    overlays: twoPass ? [] : overlays,
                    outputFormat: outputFormat, cropToFill: cropToFill,
                    renderAtNativeSize: twoPass,
                    forExport: true
                )
                try Task.checkCancellation()
                // BARRE PARTAGÉE ENTRE LES PHASES RÉELLEMENT PRÉVUES.
                //
                // L'export compte jusqu'à trois étapes — lissage, composition,
                // agrandissement — et chacune rapporte sa propre progression de
                // 0 à 1. Sans ce partage, la barre repartirait de zéro à chaque
                // étape, ou atteindrait 100 % avant la dernière.
                let composeBase = smoothing.isEmpty ? 0 : Self.smoothingShare
                let remaining = 1 - composeBase
                let composeSpan = twoPass ? remaining / 2 : remaining
                var fileURL = try await MontageComposer.export(
                    montage, outputFilename: outputFilename
                ) { value in
                    Task { @MainActor in
                        self?.progress = composeBase + value * composeSpan
                    }
                }
                try Task.checkCancellation()

                if twoPass {
                    let upscaleBase = composeBase + composeSpan
                    let upscaleSpan = 1 - upscaleBase
                    // CIBLE PRISE SUR LA COMPOSITION, jamais recalculée : le
                    // format qu'elle a réellement retenu est le seul qui
                    // corresponde aux images qu'elle a produites.
                    let target = montage.outputSize == .zero
                        ? outputFormat.renderSize(sourceOriented: sourceOriented)
                        : montage.outputSize
                    let upscaled = try await MontageUpscaler.upscale(
                        source: fileURL, to: target, overlays: overlays,
                        frameRate: 60
                    ) { value in
                        Task { @MainActor in
                            self?.progress = upscaleBase + value * upscaleSpan
                        }
                    }
                    // Le fichier natif a joué son rôle : il ne sert plus qu'à
                    // occuper de la place.
                    try? FileManager.default.removeItem(at: fileURL)
                    fileURL = upscaled
                }
                try Task.checkCancellation()
                _ = try await PhotoExportService.saveToPhotos(fileURL: fileURL,
                                                             projectName: albumName)
                try? FileManager.default.removeItem(at: fileURL)
                // ANNULATION RESPECTÉE JUSQU'AU BOUT. L'écriture dans Photos
                // dure des dizaines de secondes sur un montage long, barre à
                // 100 % : c'est précisément là qu'on croit à un blocage et
                // qu'on touche la croix. Sans ce point de contrôle, l'export
                // s'annonçait « enregistré » et lançait quand même toute la
                // file de clips, que rien n'arrêtait ensuite.
                try Task.checkCancellation()
                // CLIPS ENFILÉS APRÈS, jamais pendant : deux rendus 4K
                // simultanés se disputeraient l'encodeur et l'appareil
                // chaufferait pour rien. La file démarre d'elle-même et
                // survit à la fermeture de l'écran, comme cet export.
                if !clipsAfterwards.isEmpty {
                    RenderQueueController.shared.enqueue(passageIDs: clipsAfterwards)
                }
                self?.finish(.saved)
            } catch is CancellationError {
                self?.finish(.cancelled)
            } catch {
                self?.finish(.failed(error.localizedDescription))
            }
        }
    }

    /// Annule l'export en cours (fermeture de l'écran, suppression du projet).
    func cancel() {
        guard isExporting else { return }
        task?.cancel()
    }

    /// Marque le résultat comme vu — l'écran l'a annoncé, il ne le rejouera pas.
    func consumeOutcome() {
        lastOutcome = nil
        lastOutcomeProject = nil
    }

    private func finish(_ outcome: Outcome) {
        isExporting = false
        progress = 0
        lastOutcomeProject = projectName
        projectName = nil
        lastOutcome = outcome
        lastOutcomeToken = UUID()
        task = nil
    }
}
