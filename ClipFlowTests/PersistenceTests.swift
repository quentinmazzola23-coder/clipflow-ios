//
//  PersistenceTests.swift
//  ClipFlowTests
//
//  Persistance SwiftData en mémoire : insertion, relations, relecture.
//

import Testing
import SwiftData
import Foundation
import SwiftUI
import PhotosUI
import CoreMedia
@testable import ClipFlow

@MainActor
struct PersistenceTests {

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(
            for: ClipProject.self, Rush.self, Passage.self, MusicTrack.self, OverlayLayer.self,
            configurations: configuration
        )
    }

    @Test func projectRoundTrip() throws {
        let container = try makeContainer()
        let context = container.mainContext

        let project = ClipProject(name: "Test")
        project.finalDurationCentiseconds = 130
        context.insert(project)

        let rush = Rush()
        rush.orderIndex = 0
        rush.originalFilename = "IMG_0001.mov"
        rush.durationValue = 600 * 8
        rush.durationTimescale = 600
        rush.project = project
        context.insert(rush)

        let passage = Passage()
        passage.validationIndex = 0
        passage.setStart(CMTime(value: 1200, timescale: 600)) // 2 s
        passage.sourceDurationValue = 13
        passage.sourceDurationTimescale = 20
        passage.categories = ["type:reveal", "lieu:grange"]
        passage.rush = rush
        passage.project = project
        context.insert(passage)
        try context.save()

        let projects = try context.fetch(FetchDescriptor<ClipProject>())
        #expect(projects.count == 1)
        let fetched = try #require(projects.first)
        #expect(fetched.rushes.count == 1)
        #expect(fetched.passages.count == 1)

        let fetchedPassage = try #require(fetched.passages.first)
        #expect(abs(fetchedPassage.start.seconds - 2.0) < 1e-9)
        #expect(abs(fetchedPassage.sourceDuration.seconds - 0.65) < 1e-9)
        #expect(fetchedPassage.categories.contains("lieu:grange"))
        #expect(fetchedPassage.rush === fetched.rushes.first)
    }

    @Test func cascadeDeleteRemovesChildren() throws {
        let container = try makeContainer()
        let context = container.mainContext

        let project = ClipProject(name: "À supprimer")
        context.insert(project)
        let rush = Rush()
        rush.project = project
        context.insert(rush)
        let passage = Passage()
        passage.rush = rush
        passage.project = project
        context.insert(passage)
        try context.save()

        context.delete(project)
        try context.save()

        #expect(try context.fetch(FetchDescriptor<Rush>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<Passage>()).isEmpty)
    }

    @Test func categoryGroupsEncodeDecode() {
        let groups = [CategoryGroup(name: "essai", options: ["a", "b"])]
        let data = CategoryGroup.encode(groups)
        let decoded = CategoryGroup.decode(data)
        #expect(decoded == groups)
    }

    @Test func interruptedImportRestoresSelectionOrderAndCompletedFilesFromDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("resume.store")
        let fixture = try await SyntheticVideoFactory.makeClip(fps: 30, frames: 6)
        defer { try? FileManager.default.removeItem(at: fixture) }
        var files: [URL] = []
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        func openStore() throws -> ModelContainer {
            try ModelContainer(for: ClipProject.self, Rush.self, Passage.self, MusicTrack.self, OverlayLayer.self,
                               configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
        }
        let ids = ["first", "offline", "third", "staged"]
        do {
            let container = try openStore()
            let context = container.mainContext
            let project = ClipProject(name: "Reprise")
            context.insert(project)
            try context.save()
            let controller = ImportController { entry, provider in
                #expect(provider != nil)
                guard entry.assetID != "offline" && entry.assetID != "staged" else { throw URLError(.notConnectedToInternet) }
                let destination = entry.destination(extension: "mov")
                files.append(destination)
                try FileManager.default.copyItem(at: fixture, to: destination)
                return try await PhotoImporter.importSingle(entry, item: nil)
            }
            try controller.start(items: ids.map { PhotosPickerItem(itemIdentifier: $0) },
                                 project: project, context: context)
            #expect(try PendingImportBatch(project: project).entries.map(\.assetID) == ids.map(Optional.some))
            await controller.waitUntilIdle(project)
            #expect(project.rushes.count == 2)
            let pending = try PendingImportBatch(project: project)
            #expect(pending.total == 4)
            let remaining = try #require(pending.entries.last)
            #expect(pending.entries.compactMap(\.assetID) == ["offline", "staged"])
            // Copie terminée, processus tué avant la sauvegarde des métadonnées.
            let destination = remaining.destination(extension: "mov")
            files.append(destination)
            try FileManager.default.copyItem(at: fixture, to: destination)
        }
        let reopened = try openStore()
        let context = reopened.mainContext
        let project = try #require(context.fetch(FetchDescriptor<ClipProject>()).first)
        var retried: [String] = []
        var downloads: [String] = []
        let controller = ImportController { entry, provider in
            #expect(provider == nil)
            retried.append(entry.assetID ?? "")
            files.append(entry.destination(extension: "mov"))
            return try await PhotoImporter.importSingle(entry, item: provider) { id in
                downloads.append(id)
                let file = directory.appendingPathComponent("download.mov")
                try FileManager.default.copyItem(at: fixture, to: file)
                return file
            }
        }
        controller.resumePending(context: context)
        controller.resumePending(context: context)
        await controller.waitUntilIdle(project)
        #expect(retried == ["offline", "staged"])
        #expect(downloads == ["offline"])
        #expect(project.pendingImportData == nil)
        #expect(project.rushes.sorted { $0.orderIndex < $1.orderIndex }.compactMap(\.assetIdentifier) == ids)
        #expect(project.rushes.allSatisfy { $0.durationValue > 0 && $0.fileSizeBytes > 0 })
    }

    @Test func cancelledImportIsNotScheduledOnRelaunch() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let project = ClipProject(name: "Annulation")
        context.insert(project)
        try context.save()
        let controller = ImportController { _, _ in
            Issue.record("Un import annulé ne doit pas démarrer")
            throw CancellationError()
        }
        try controller.start(items: [PhotosPickerItem(itemIdentifier: "cancelled")],
                             project: project, context: context)
        try controller.cancel(project, context: context)
        controller.resumePending(context: context)
        await Task.yield()
        #expect(project.pendingImportData == nil)
        #expect(project.rushes.isEmpty)
    }
}
