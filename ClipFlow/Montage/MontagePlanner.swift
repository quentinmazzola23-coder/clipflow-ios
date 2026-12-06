//
//  MontagePlanner.swift
//  ClipFlow
//
//  PLACEMENT des passages validés sur les créneaux de rythme.
//
//  Principe : l'utilisateur a déjà choisi le DÉBUT de chaque clip (le point
//  d'entrée validé au dérushage). La musique décide de la DURÉE : chaque
//  passage occupe le prochain créneau, dans l'ordre de validation, et sa fin
//  tombe sur le beat de fin du créneau. Aucune décision créative ici — de
//  l'arithmétique de temps rationnelle, entièrement testable.
//
//  Toute la chaîne travaille sur UNE SEULE conversion des instants de beat en
//  CMTime (timescale 600) : les durées sont des différences de ces valeurs
//  arrondies, donc leur somme retombe EXACTEMENT sur les bornes — aucun
//  cumul d'erreur d'arrondi possible, quel que soit le nombre de clips.
//

import Foundation
import CoreMedia

/// Un passage candidat au montage, réduit à ce que le placement doit savoir.
struct MontageClipCandidate: Sendable, Equatable {
    /// Identifiant opaque (index du passage) — restitué dans le placement.
    var id: Int
    /// Début du clip DANS SON FICHIER (plage cachée ou copie source).
    var startInFile: CMTime
    /// Durée totale du fichier — borne ce qu'on peut y prélever.
    var fileDuration: CMTime
    /// Vitesse de lecture du passage (1/2 = ralenti 0,5×).
    var speed: RationalSpeed
    var durationChoice: ClipDurationChoice = .automatic
}

/// Un clip posé sur un créneau.
struct MontagePlacement: Sendable, Equatable, Codable {
    var clipID: Int
    var slotIndex: Int
    /// Plage à prélever dans le fichier du clip (temps source).
    @StoredTimeRange var sourceRange: CMTimeRange
    /// Position et durée dans le MONTAGE (temps composition, zéro = début).
    @StoredTime var timelineStart: CMTime
    @StoredTime var timelineDuration: CMTime
    var section: BeatSection
}

/// Résultat complet du placement — y compris ce qui n'a PAS pu être placé,
/// parce qu'un montage qui tait ses trous ment sur son contenu.
struct MontagePlan: Sendable, Equatable, Codable {
    var placements: [MontagePlacement]
    /// Identifiants des clips écartés : leur fichier ne couvre pas la durée
    /// du créneau depuis leur point d'entrée.
    var skippedClipIDs: [Int]
    /// Durée totale du montage (fin du dernier créneau rempli).
    @StoredTime var totalDuration: CMTime
    /// Début de la fenêtre dans la musique (pour caler la piste audio).
    @StoredTime var musicStart: CMTime
}

enum MontagePlanner {

    /// A smoothed window has its own time origin. Replace all ranges for one
    /// clip only if the resulting samples fit the real replacement video track.
    /// Returning nil leaves both the original plan and URL usable unchanged.
    static func rebasingSource(in plan: MontagePlan, clipID: Int,
                               originalWindow: CMTimeRange,
                               replacementVideoRange: CMTimeRange) -> MontagePlan? {
        guard originalWindow.isValid, replacementVideoRange.isValid,
              CMTimeCompare(originalWindow.duration, .zero) > 0,
              CMTimeCompare(replacementVideoRange.duration, .zero) > 0 else { return nil }
        let indices = plan.placements.indices.filter { plan.placements[$0].clipID == clipID }
        guard !indices.isEmpty else { return nil }
        var rebased = plan
        for index in indices {
            let source = plan.placements[index].sourceRange
            guard CMTimeCompare(source.start, originalWindow.start) >= 0,
                  CMTimeCompare(source.end, originalWindow.end) <= 0 else { return nil }
            let offset = CMTimeSubtract(source.start, originalWindow.start)
            let range = CMTimeRange(start: CMTimeAdd(replacementVideoRange.start, offset),
                                    duration: source.duration)
            guard CMTimeCompare(range.start, replacementVideoRange.start) >= 0,
                  CMTimeCompare(range.end, replacementVideoRange.end) <= 0 else { return nil }
            rebased.placements[index].sourceRange = range
        }
        return rebased
    }

    static func musicEntry(forClipID clipID: Int, in plan: MontagePlan) -> CMTime {
        if let placement = plan.placements.first(where: { $0.clipID == clipID }) {
            return CMTimeAdd(plan.musicStart, placement.timelineStart)
        }
        let previous = plan.placements.last(where: { $0.clipID < clipID })
        let relativeEnd = previous.map { CMTimeAdd($0.timelineStart, $0.timelineDuration) } ?? .zero
        return CMTimeAdd(plan.musicStart, relativeEnd)
    }

    /// Variable lengths share a single boundary between adjacent clips. The
    /// original path remains unchanged for projects without individual choices.
    static func plan(map: BeatMap, density: CutDensity,
                     clips: [MontageClipCandidate], windowStart: Double) -> MontagePlan {
        guard clips.contains(where: { $0.durationChoice != .automatic }) else {
            return plan(slots: map.slots(from: windowStart, density: density),
                        clips: clips, windowStart: windowStart)
        }
        let empty = MontagePlan(placements: [], skippedClipIDs: [], totalDuration: .zero,
                                musicStart: CMTime(seconds: windowStart, preferredTimescale: timescale))
        guard map.beatTimes.count >= 2, map.beatTimes.count == map.sections.count,
              let firstIndex = map.beatTimes.firstIndex(where: { $0 >= windowStart }) else { return empty }
        let origin = CMTime(seconds: map.beatTimes[firstIndex], preferredTimescale: timescale)
        var current = origin
        var position = Double(firstIndex)
        var placements: [MontagePlacement] = []
        var skipped: [Int] = []
        for clip in clips {
            let end: CMTime
            let nextPosition: Double
            switch clip.durationChoice {
            case .exact(let centiseconds):
                guard centiseconds >= 10 else { skipped.append(clip.id); continue }
                end = CMTimeAdd(current, ExactDuration(centiseconds: centiseconds).cmTime)
                // A precise clip may use the tail after the last detected beat.
                nextPosition = map.beatPosition(at: end.seconds) ?? Double(map.beatTimes.count)
            case .automatic, .beats:
                let count: Double
                if case .beats(let units) = clip.durationChoice {
                    guard units > 0 else { skipped.append(clip.id); continue }
                    count = Double(units) / 2
                } else { count = density.beatsPerCut }
                nextPosition = position + count
                guard let seconds = map.time(atBeatPosition: nextPosition) else {
                    skipped.append(clip.id); continue
                }
                end = CMTime(seconds: seconds, preferredTimescale: timescale)
            }
            let duration = CMTimeSubtract(end, current)
            guard duration.seconds >= BeatMap.minimumSlotDuration,
                  end.seconds <= map.duration + 1.0 / Double(timescale),
                  clip.speed.numerator > 0, clip.speed.denominator > 0,
                  CMTimeCompare(clip.startInFile, .zero) >= 0 else {
                skipped.append(clip.id); continue
            }
            let required = TimeMath.reduce(CMTimeMultiplyByRatio(duration,
                multiplier: Int32(clip.speed.numerator), divisor: Int32(clip.speed.denominator)))
            guard CMTimeCompare(CMTimeAdd(clip.startInFile, required), clip.fileDuration) <= 0 else {
                skipped.append(clip.id); continue
            }
            let sectionIndex = min(max(Int(position.rounded(.down)), 0), map.sections.count - 1)
            placements.append(MontagePlacement(clipID: clip.id, slotIndex: placements.count,
                sourceRange: CMTimeRange(start: clip.startInFile, duration: required),
                timelineStart: CMTimeSubtract(current, origin), timelineDuration: duration,
                section: map.sections[sectionIndex]))
            current = end
            position = nextPosition
        }
        return MontagePlan(placements: placements, skippedClipIDs: skipped,
                           totalDuration: CMTimeSubtract(current, origin), musicStart: origin)
    }

    /// Base de temps commune du montage. 600 divise 24, 30 et 60 i/s.
    static let timescale: CMTimeScale = 600

    /// Place les clips sur les créneaux, dans l'ordre.
    ///
    /// - Un créneau consomme le PROCHAIN clip dont le fichier couvre la durée
    ///   requise ; les clips trop courts sont écartés (jamais tronqués : une
    ///   coupe qui ne tombe pas sur le beat est pire qu'un clip absent).
    /// - Le montage s'arrête quand il n'y a plus de clips — les créneaux
    ///   restants ne produisent rien.
    static func plan(slots: [BeatSlot],
                     clips: [MontageClipCandidate],
                     windowStart: Double) -> MontagePlan {
        // CONVERSION UNIQUE ET BORNES PARTAGÉES. Chaque DÉBUT de créneau est
        // converti une seule fois ; la FIN d'un créneau contigu au suivant
        // EST le début du suivant — le même CMTime, pas une reconversion.
        // Sans ce partage, « fin de k » (start + duration en Double) et
        // « début de k+1 » peuvent s'arrondir sur deux ticks différents de
        // 1/600, et le télescopage casse d'un tick — mesuré en CI sur des
        // créneaux fabriqués par k × 0,4.
        let starts = slots.map { CMTime(seconds: $0.start, preferredTimescale: timescale) }
        let boundaries: [(start: CMTime, end: CMTime)] = slots.indices.map { index in
            let slot = slots[index]
            let end: CMTime
            if index + 1 < slots.count,
               abs(slot.start + slot.duration - slots[index + 1].start) < 0.002 {
                end = starts[index + 1] // borne PARTAGÉE : contiguïté exacte
            } else {
                end = CMTime(seconds: slot.start + slot.duration,
                             preferredTimescale: timescale)
            }
            return (starts[index], end)
        }
        // ORIGINE = LE PREMIER CRÉNEAU, jamais windowStart brut. Les créneaux
        // démarrent au premier beat ≥ windowStart : la moindre différence
        // entre les deux (fenêtre suggérée entre deux beats, arrondi de
        // persistance) deviendrait une amorce de VIDÉO NOIRE en tête du
        // fichier, musique par-dessus. La musique démarre au même instant —
        // l'alignement est préservé par construction, tout est différence
        // des mêmes CMTime.
        let origin = boundaries.first?.start
            ?? CMTime(seconds: windowStart, preferredTimescale: timescale)

        var placements: [MontagePlacement] = []
        var skipped: [Int] = []
        var clipIterator = clips.makeIterator()
        var pending = clipIterator.next()
        var lastEnd = CMTime.zero

        for (slotIndex, slot) in slots.enumerated() {
            guard pending != nil else { break }
            let slotDuration = CMTimeSubtract(boundaries[slotIndex].end,
                                              boundaries[slotIndex].start)
            guard CMTimeCompare(slotDuration, .zero) > 0 else { continue }

            // Chercher le prochain clip capable de couvrir ce créneau.
            var placed = false
            while let clip = pending {
                // Durée SOURCE requise = durée créneau × vitesse (0,5× → moitié).
                let required = TimeMath.reduce(CMTimeMultiplyByRatio(
                    slotDuration,
                    multiplier: Int32(clip.speed.numerator),
                    divisor: Int32(clip.speed.denominator)
                ))
                let sourceEnd = CMTimeAdd(clip.startInFile, required)
                if CMTimeCompare(sourceEnd, clip.fileDuration) <= 0 {
                    let timelineStart = CMTimeSubtract(boundaries[slotIndex].start, origin)
                    placements.append(MontagePlacement(
                        clipID: clip.id,
                        slotIndex: slotIndex,
                        sourceRange: CMTimeRange(start: clip.startInFile, duration: required),
                        timelineStart: timelineStart,
                        timelineDuration: slotDuration,
                        section: slot.section
                    ))
                    lastEnd = CMTimeAdd(timelineStart, slotDuration)
                    pending = clipIterator.next()
                    placed = true
                    break
                }
                // Fichier trop court pour CE créneau : clip écarté, pas
                // raccourci — le créneau essaie le clip suivant.
                skipped.append(clip.id)
                pending = clipIterator.next()
            }
            _ = placed
        }

        return MontagePlan(placements: placements,
                           skippedClipIDs: skipped,
                           totalDuration: lastEnd,
                           musicStart: origin)
    }
}
