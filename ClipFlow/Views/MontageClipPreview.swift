//
//  MontageClipPreview.swift
//  ClipFlow
//
//  REVOIR UN CLIP depuis la liste du montage.
//
//  Le numéro affiché sur l'aperçu du montage ne sert que si l'on peut vérifier
//  à quoi il correspond. Sans cet écran, on lisait « 47 », on ouvrait la liste,
//  et on tombait sur une ligne avec une vignette d'une image — pas de quoi
//  décider de garder ou de rejeter un plan.
//
//  Il joue EN BOUCLE, comme la sélection au dérushage : un plan d'une seconde
//  vu une fois ne se juge pas.
//

import SwiftUI
import AVKit
import AVFoundation

struct MontageClipPreview: View {
    let passage: Passage
    var beatMap: BeatMap? = nil
    var onChanged: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var loopObserver: NSObjectProtocol?
    @State private var unavailable = false
    @State private var unavailableMessage = "Ni plage cachée ni copie source sur cet appareil."
    @State private var showDuration = false
    @State private var durationRevision = 0

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                } else if unavailable {
                    ContentUnavailableView(
                        "Clip illisible",
                        systemImage: "exclamationmark.triangle",
                        description: Text(unavailableMessage)
                    )
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(passage.rush?.originalFilename ?? "Clip")
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Text(passage.durationChoice == .automatic
                         ? ExactDuration(centiseconds: passage.finalDurationCentiseconds).label
                         : passage.durationChoice.label)
                        .font(.subheadline.monospacedDigit())
                    Spacer()
                    Button {
                        player?.pause()
                        showDuration = true
                    } label: { Label("Durée", systemImage: "timer") }
                        .buttonStyle(.borderedProminent)
                }
                .padding().background(.ultraThinMaterial)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
        .sheet(isPresented: $showDuration, onDismiss: { durationRevision += 1 }) {
            ClipDurationSheet(passage: passage, beatMap: beatMap) { onChanged() }
        }
        .task(id: durationRevision) { await load() }
        .onDisappear {
            // Le lecteur ET son observateur partent ensemble : un observateur
            // survivant relancerait la lecture d'un élément que plus personne
            // n'affiche, son compris.
            player?.pause()
            if let loopObserver {
                NotificationCenter.default.removeObserver(loopObserver)
            }
            loopObserver = nil
            player = nil
        }
    }

    private func load() async {
        player?.pause()
        if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
        loopObserver = nil
        player = nil
        unavailable = false
        guard var source = MediaAvailabilityService.exportSource(for: passage) else {
            unavailableMessage = "Ni plage cachée ni copie source sur cet appareil."
            unavailable = true
            return
        }
        if case .beats = passage.durationChoice {
            guard let project = passage.project,
                  let plan = await ClipDurationEditor.rhythmicPlan(for: project, map: beatMap),
                  let index = project.orderedPassages.firstIndex(where: { $0.persistentModelID == passage.persistentModelID }),
                  let placement = plan.placements.first(where: { $0.clipID == index }) else {
                unavailableMessage = "Ce clip ne couvre pas sa durée musicale actuelle. Ouvrez Durée pour le raccourcir ou réimportez le rush original."
                unavailable = true
                return
            }
            source.rangeInFile.duration = placement.sourceRange.duration
        }
        guard !Task.isCancelled else { return }
        let rate = Float(passage.speedNumerator) / Float(max(1, passage.speedDenominator))
        let asset = AVURLAsset(url: source.url)
        let item = AVPlayerItem(asset: asset)
        // BORNÉ À LA PLAGE DU CLIP : sans cela on regarderait toute la plage
        // cachée, marges comprises, et on jugerait un plan qu'on n'a pas monté.
        item.forwardPlaybackEndTime = source.rangeInFile.end
        let created = AVPlayer(playerItem: item)
        // PUBLIÉ AVANT LE SEEK, et c'est la correction d'un vrai piège.
        //
        // Un seek à tolérance nulle sur du 4K prend plusieurs centaines de
        // millisecondes. Refermer la feuille pendant ce temps — geste banal,
        // on s'est trompé de ligne — faisait passer `onDisappear` sur un
        // `player` encore nil : il n'avait rien à arrêter. La suite du
        // chargement installait ensuite un lecteur et un observateur que plus
        // aucune vue ne détenait, et le son continuait sans moyen de l'arrêter.
        player = created
        await created.seek(to: source.rangeInFile.start,
                           toleranceBefore: .zero, toleranceAfter: .zero)
        // La feuille a pu partir pendant le seek.
        guard !Task.isCancelled else {
            created.pause()
            created.replaceCurrentItem(with: nil)
            player = nil
            return
        }
        loopObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: .main
        ) { _ in
            Task { @MainActor in
                await created.seek(to: source.rangeInFile.start,
                                   toleranceBefore: .zero, toleranceAfter: .zero)
                created.rate = rate > 0 ? rate : 1
            }
        }
        // VITESSE DU CLIP, pas la vitesse réelle.
        //
        // Un clip à 0,5× prélève une demi-seconde de rush pour une seconde de
        // montage : le jouer à vitesse normale montrait la bonne image mais
        // deux fois trop vite, et la boucle durait la moitié de la durée
        // annoncée juste au-dessus dans la liste. On jugeait un plan sur un
        // rythme qui n'est pas le sien.
        created.rate = rate > 0 ? rate : 1
    }
}
