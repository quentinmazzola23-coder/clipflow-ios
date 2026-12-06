//
//  ReviewView.swift
//  ClipFlow
//
//  Mode Relecture : passages validés lus à la suite, dans l'ordre de capture,
//  depuis les PROXYS (réactivité maximale, pas de flux optique ici).
//  Actions : lecture continue, suppression, réordonnancement, catégories.
//

import SwiftUI
import SwiftData
import CoreMedia

struct ReviewView: View {
    @Bindable var project: ClipProject
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var playback = ProxyPlaybackEngine()
    @State private var blockedMessage: String?
    @State private var playAllTask: Task<Void, Never>?
    @State private var currentPassageID: PersistentIdentifier?
    /// MÊME filet que l'écran de dérushage. Supprimer un clip d'ici était la
    /// suppression la PLUS coûteuse de l'app — elle emporte le travail de
    /// sélection ET la plage cachée — et c'était la seule sans retour possible.
    @State private var undo = DeletionUndo()
    @State private var durationPassage: Passage?

    /// Ordre de relecture = ordre de capture (rush, puis position dans le rush).
    private var reviewOrder: [Passage] {
        project.visiblePassages.sorted { a, b in
            let ra = a.rush?.orderIndex ?? 0
            let rb = b.rush?.orderIndex ?? 0
            if ra != rb { return ra < rb }
            return CMTimeCompare(a.start, b.start) < 0
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PlayerLayerView(player: playback.player)
                .frame(maxHeight: 260)

            HStack {
                Button {
                    playAllTask == nil ? startPlayAll() : stopPlayAll()
                } label: {
                    Label(playAllTask == nil ? "Tout lire" : "Arrêter",
                          systemImage: playAllTask == nil ? "play.fill" : "stop.fill")
                }
                .buttonStyle(.glassProminent)
                .tint(Theme.accent)
                Spacer()
                Text("\(reviewOrder.count) clip(s)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding()

            List {
                ForEach(reviewOrder) { passage in
                    PassageRow(
                        passage: passage,
                        isCurrent: passage.persistentModelID == currentPassageID
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { UsageStatistics.shared.command(.review, .play); playOne(passage) }
                    .allowedTouches(.review)
                    .swipeActions(edge: .leading) {
                        Button {
                            stopPlayAll()
                            durationPassage = passage
                        } label: { Label("Durée", systemImage: "timer") }
                            .tint(Theme.accent)
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            delete(passage)
                        } label: {
                            Label("Supprimer", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
        .alert("Action impossible", isPresented: Binding(
            get: { blockedMessage != nil },
            set: { if !$0 { blockedMessage = nil } }
        )) {
            Button("OK") { blockedMessage = nil }
        } message: {
            Text(blockedMessage ?? "")
        }
        .usageFrame()
        .navigationTitle("Relecture")
        .sheet(item: $durationPassage) { passage in
            ClipDurationSheet(passage: passage) {}
        }
        .onChange(of: durationPassage?.persistentModelID) { _, shown in
            if shown != nil { undo.hold() } else { undo.resume() }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Fermer") {
                    stopPlayAll()
                    dismiss()
                }
            }
        }
        // EN SURIMPRESSION, coin bas droit : sous le pouce, sans rien pousser.
        // La liste garde toute sa hauteur, et aucune ligne ne se dérobe sous le
        // doigt au moment où l'annulation apparaît.
        .overlay(alignment: .bottomTrailing) {
            if let pending = undo.pending {
                UndoButton(pending: pending, count: undo.count) { undo.undo() }
                    .padding(.trailing, 16)
                    .padding(.bottom, 16)
            }
        }
        .animation(.snappy(duration: 0.22), value: undo.pending?.id)
        .onDisappear {
            stopPlayAll()
            // Un sursis ne survit pas a l'ecran qui l'affichait.
            undo.consumeNow()
        }
    }

    // MARK: - Lecture

    private func playOne(_ passage: Passage) {
        stopPlayAll()
        guard let rush = passage.rush else { return }
        currentPassageID = passage.persistentModelID
        playback.load(rush: rush)
        playback.playLoop(range: passage.sourceRange)
    }

    /// Lecture continue : chaque passage joué une fois, enchaînement automatique.
    private func startPlayAll() {
        stopPlayAll()
        let passages = reviewOrder
        playAllTask = Task {
            for passage in passages {
                guard !Task.isCancelled else { break }
                // La liste a été capturée au lancement : un clip mis en sursis
                // entre-temps ne doit plus être joué ni surligné, et sera un
                // modèle détruit dès que son sursis sera consommé.
                guard !passage.isPendingDeletion, passage.modelContext != nil else { continue }
                guard let rush = passage.rush else { continue }
                currentPassageID = passage.persistentModelID
                playback.load(rush: rush)
                playback.playLoop(range: passage.sourceRange)
                // Durée de lecture réelle du segment source (les proxys conservent
                // la base de temps du rush).
                let seconds = passage.sourceDuration.seconds
                try? await Task.sleep(for: .seconds(seconds))
            }
            // ÉPILOGUE SEULEMENT SI LA TÂCHE VIT ENCORE. Annulée (l'utilisateur
            // a tapé un passage précis), sa continuation reprend APRÈS que la
            // nouvelle lecture a démarré : ce `pause()` coupait alors le
            // passage qu'on venait de lancer, et effaçait son surlignage.
            guard !Task.isCancelled else { return }
            playback.pause()
            currentPassageID = nil
            playAllTask = nil
        }
    }

    private func stopPlayAll() {
        playAllTask?.cancel()
        playAllTask = nil
        playback.pause()
        currentPassageID = nil
    }

    private func delete(_ passage: Passage) {
        // Sa plage cachée peut être en cours de lecture par un rendu.
        if let reason = MediaAvailabilityService.blockingReason() {
            blockedMessage = reason
            return
        }
        if currentPassageID == passage.persistentModelID { stopPlayAll() }
        // MISE EN SURSIS, comme au dérushage : le fichier de plage reste en
        // place le temps qu'un « Annuler » puisse encore le rappeler.
        // JAMAIS PENDANT UN EXPORT DE MONTAGE : il lit en ce moment la plage
        // cachée de ce clip, et l'effacer sous lui ferait échouer la
        // composition après plusieurs minutes de rendu.
        if let reason = MediaAvailabilityService.blockingReason() {
            blockedMessage = reason
            return
        }
        passage.isPendingDeletion = true
        try? modelContext.save()
        undo.schedule(label: "Clip supprimé") {
            if let cached = passage.cachedRangeRelativePath {
                try? FileManager.default.removeItem(
                    at: StorageManager.url(forCachedRangeRelativePath: cached)
                )
            }
            MontageSmoothing.discard(passage)
            modelContext.delete(passage)
            // Rangs consécutifs : `validationIndex` reste la POSITION du clip,
            // donc tous les écrans affichent le même numéro pour le même clip.
            project.renumberPassages()
            try? modelContext.save()
        } restore: {
            passage.isPendingDeletion = false
            try? modelContext.save()
        }
    }
}

private struct PassageRow: View {
    let passage: Passage
    let isCurrent: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(passage.validationIndex + 1) · \(passage.rush?.originalFilename ?? "rush supprimé")")
                    .font(.subheadline)
                Text(String(format: "%.2f s → %@",
                            passage.sourceDuration.seconds,
                            ExactDuration(centiseconds: passage.finalDurationCentiseconds).label))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if passage.exportState == .exported {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
            if isCurrent {
                Image(systemName: "speaker.wave.2.fill").foregroundStyle(.blue)
            }
        }
        .padding(.vertical, 2)
    }
}
