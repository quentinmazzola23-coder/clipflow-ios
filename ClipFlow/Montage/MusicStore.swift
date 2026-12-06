//
//  MusicStore.swift
//  ClipFlow
//
//  Stockage des fichiers de la BIBLIOTHÈQUE musicale et cache des cartes de
//  rythme.
//
//  Les morceaux vivent dans Application Support (comme les sources copiées) :
//  ils appartiennent à la bibliothèque, pas à un projet, et ne doivent pas
//  être purgés par le système. La carte de rythme vit dans Caches :
//  recalculable en quelques secondes.
//

import Foundation

enum MusicStoreError: Error, LocalizedError {
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .copyFailed(let details):
            return "La copie du fichier musical a échoué. "
                + "Cause la plus fréquente : un fichier iCloud pas encore téléchargé sur ce téléphone "
                + "(ouvrez l'app Fichiers, touchez le morceau pour le télécharger, puis réessayez). "
                + "Détail : \(details)"
        }
    }
}

enum MusicStore {

    static var musicDirectory: URL {
        let url = StorageManager.applicationSupportDirectory
            .appendingPathComponent("Music", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static var beatMapsDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("BeatMaps", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Copie un fichier choisi dans Files vers le stockage du projet.
    /// L'URL du sélecteur est à PORTÉE DE SÉCURITÉ : la copie se fait dans la
    /// fenêtre start/stopAccessing — après, le fichier nous appartient.
    static func importMusic(from pickedURL: URL, filename requested: String? = nil, coordinator: NSFileCoordinator = NSFileCoordinator()) throws -> String {
        let accessing = pickedURL.startAccessingSecurityScopedResource()
        defer { if accessing { pickedURL.stopAccessingSecurityScopedResource() } }

        let filename = requested ?? (UUID().uuidString + "." + (pickedURL.pathExtension.isEmpty
                                                  ? "m4a" : pickedURL.pathExtension))
        let destination = musicDirectory.appendingPathComponent(filename)

        if FileManager.default.fileExists(atPath: destination.path) { return filename }
        let partial = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: partial) }
        // Lecture COORDONNÉE : NSFileCoordinator déclenche le téléchargement
        // iCloud du fichier et attend qu'il soit là avant de livrer l'URL —
        // la copie directe échouait sur tout morceau non téléchargé.
        var coordinationError: NSError?
        var copyError: Error?
        coordinator.coordinate(readingItemAt: pickedURL, options: [],
                                       error: &coordinationError) { readableURL in
            do {
                try Task.checkCancellation()
                let source = try FileHandle(forReadingFrom: readableURL)
                defer { try? source.close() }
                guard FileManager.default.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let output = try FileHandle(forWritingTo: partial)
                do {
                    while let bytes = try source.read(upToCount: 1 << 20), !bytes.isEmpty {
                        try Task.checkCancellation()
                        try output.write(contentsOf: bytes)
                    }
                    try output.close()
                } catch { try? output.close(); throw error }
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: partial, to: destination)
                StorageManager.excludeFromBackup(destination)
            } catch {
                copyError = error
            }
        }
        try Task.checkCancellation()
        if let coordinationError {
            throw MusicStoreError.copyFailed(coordinationError.localizedDescription)
        }
        if let copyError {
            throw MusicStoreError.copyFailed(copyError.localizedDescription)
        }
        return filename
    }

    static func url(forMusicFilename filename: String) -> URL {
        musicDirectory.appendingPathComponent(filename)
    }

    static func deleteMusic(filename: String) {
        try? FileManager.default.removeItem(at: url(forMusicFilename: filename))
        try? FileManager.default.removeItem(at: beatMapURL(musicFilename: filename))
    }

    // MARK: - Cache des cartes de rythme

    private static func beatMapURL(musicFilename: String) -> URL {
        beatMapsDirectory.appendingPathComponent(
            musicFilename + ".v\(BeatMap.schemaVersion).json"
        )
    }

    static func cachedBeatMap(musicFilename: String) -> BeatMap? {
        guard let data = try? Data(contentsOf: beatMapURL(musicFilename: musicFilename)) else {
            return nil
        }
        return try? JSONDecoder().decode(BeatMap.self, from: data)
    }

    static func saveBeatMap(_ map: BeatMap, musicFilename: String) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: beatMapURL(musicFilename: musicFilename), options: .atomic)
    }
}
