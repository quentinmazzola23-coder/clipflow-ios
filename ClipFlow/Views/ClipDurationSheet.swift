import SwiftUI
import SwiftData

struct ClipDurationSheet: View {
    let passage: Passage
    var beatMap: BeatMap?
    var musicStart: Double?
    var onChanged: () -> Void

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var mode = "automatic"
    @State private var durationText = "1,30"
    @State private var halfUnits = 2
    @State private var saving = false
    @State private var error: String?
    @State private var resolvedMusicStart: Double?
    @State private var loadingRhythm = true

    private var map: BeatMap? {
        if let beatMap { return beatMap }
        guard let filename = passage.project?.musicFilename else { return nil }
        return MusicStore.cachedBeatMap(musicFilename: filename)
    }

    private var choice: ClipDurationChoice? {
        if mode == "automatic" { return .automatic }
        if mode == "beats" { return .beats(halfUnits: halfUnits) }
        guard let seconds = Double(durationText.replacingOccurrences(of: ",", with: ".")),
              seconds.isFinite, seconds >= 0.1, seconds <= 3600 else { return nil }
        return .exact(centiseconds: Int((seconds * 100).rounded()))
    }

    private var resolved: ExactDuration? {
        guard let choice else { return nil }
        if mode == "beats" && (loadingRhythm || resolvedMusicStart == nil) { return nil }
        return ClipDurationEditor.resolvedDuration(choice, passage: passage, map: map, musicStart: resolvedMusicStart)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Durée du clip \(passage.validationIndex + 1)") {
                    Picker("Choix", selection: $mode) {
                        Text("Automatique").tag("automatic")
                        Text("Secondes").tag("exact")
                        Text("Temps").tag("beats")
                    }
                    .pickerStyle(.segmented)
                    if mode == "exact" {
                        HStack {
                            Text("Durée précise")
                            TextField("1,30", text: $durationText)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .accessibilityLabel("Durée en secondes")
                            Text("s")
                        }
                        Text("De 0,10 s à 3 600 s, selon la vidéo disponible. Les coupes suivantes peuvent être décalées des beats.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if mode == "beats" {
                        Picker("Longueur musicale", selection: $halfUnits) {
                            ForEach(ClipDurationChoice.beatOptions, id: \.self) { units in
                                Text(ClipDurationChoice.beats(halfUnits: units).label).tag(units)
                            }
                        }
                        if loadingRhythm {
                            ProgressView("Calcul de la position musicale…")
                        } else if map == nil {
                            Text("Choisissez une musique dans Montage pour activer les temps.")
                                .foregroundStyle(.secondary)
                        } else if resolvedMusicStart == nil {
                            Text("Ce clip n’est pas placé dans le montage. Vérifiez sa disponibilité, sa durée et son statut, ou choisissez une durée en secondes.")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("La durée suit les beats de la musique à la position du clip dans le montage.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Ce clip suit le rythme général du montage. Son export individuel conserve sa durée actuelle.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let resolved {
                    Section {
                        LabeledContent("Durée finale", value: resolved.label)
                        Text("Appliquée à ce clip et à son export individuel. La vidéo exportée est arrondie à l’image la plus proche.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle("Durée du clip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard let choice else { return }
                        saving = true
                        Task {
                            do {
                                try await ClipDurationEditor.apply(choice, to: passage, map: map,
                                                                   musicStart: resolvedMusicStart, in: context)
                                onChanged()
                                dismiss()
                            } catch { self.error = error.localizedDescription }
                            saving = false
                        }
                    } label: {
                        if saving { ProgressView() } else { Text("Appliquer") }
                    }
                    .disabled(saving || resolved == nil)
                }
            }
            .disabled(saving)
        }
        .interactiveDismissDisabled(saving)
        .task {
            if let project = passage.project,
               let plan = await ClipDurationEditor.rhythmicPlan(for: project, map: map),
               let index = project.orderedPassages.firstIndex(where: { $0.persistentModelID == passage.persistentModelID }) {
                // A skipped clip still has an insertion point: the end of
                // preceding placed clips. It must remain possible to shorten
                // an eight-beat clip to one beat so it fits again.
                resolvedMusicStart = MontagePlanner.musicEntry(forClipID: index, in: plan).seconds
            } else { resolvedMusicStart = musicStart }
            loadingRhythm = false
        }
        .onAppear {
            mode = passage.durationChoiceRaw
            halfUnits = passage.durationBeatHalfUnits
            durationText = String(format: "%.2f", Double(passage.finalDurationCentiseconds) / 100)
        }
    }
}
