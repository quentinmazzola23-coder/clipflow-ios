import UIKit
import BackgroundTasks
import SwiftData

/// The continued task is issued only from a user-initiated foreground operation.
@MainActor
final class BackgroundWork {
    static let shared = BackgroundWork()
    private struct Job {
        var title: String
        var fraction: Double = 0
        let suspend: () -> Void
    }
    private var jobs: [UUID: Job] = [:]
    private var continued: BGContinuedProcessingTask?
    private var maintenance: BGProcessingTask?
    private var fallback: UIBackgroundTaskIdentifier = .invalid
    private var submitted = false
    private var container: ModelContainer?
    private(set) var suspended = false
    private var activeID: String { (Bundle.main.bundleIdentifier ?? "") + ".continued.active" }
    private var restoreID: String { (Bundle.main.bundleIdentifier ?? "") + ".work.restore" }

    func register(_ container: ModelContainer) {
        self.container = container
        BGTaskScheduler.shared.register(forTaskWithIdentifier: activeID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let ticket = task as? BGContinuedProcessingTask, !self.jobs.isEmpty else {
                    task.setTaskCompleted(success: false); return
                }
                self.continued = ticket
                ticket.expirationHandler = { Task { @MainActor in self.expire() } }
                self.endFallback()
                self.report()
            }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: restoreID, using: .main) { task in
            MainActor.assumeIsolated {
                guard let ticket = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
                self.maintenance = ticket
                ticket.expirationHandler = { Task { @MainActor in self.expire() } }
                self.restore()
                Task { @MainActor in
                    await Task.yield()
                    if self.jobs.isEmpty { self.finishTickets(success: true) }
                }
            }
        }
    }

    func restore() {
        guard let context = container?.mainContext else { return }
        suspended = false
        ImportController.shared.resumePending(context: context)
        MediaPreparation.shared.restore(context)
        OverlayImport.shared.restore(context)
        MusicLibraryController.shared.resumePending(context: context)
        RenderQueueController.shared.recover(container: context.container)
        MontageExportController.shared.restore(context: context)
    }

    func scheduleRestore() {
        guard container != nil else { return }
        let request = BGProcessingTaskRequest(identifier: restoreID)
        try? BGTaskScheduler.shared.submit(request)
    }

    func begin(_ title: String, onSuspend: @escaping () -> Void) -> UUID {
        let id = UUID()
        jobs[id] = Job(title: title, suspend: onSuspend)
        if container != nil && !suspended && maintenance == nil && !submitted {
            if fallback == .invalid {
                fallback = UIApplication.shared.beginBackgroundTask(withName: title) {
                    Task { @MainActor in self.expire() }
                }
            }
            if UIApplication.shared.applicationState != .background {
                let request = BGContinuedProcessingTaskRequest(identifier: activeID, title: title, subtitle: "En cours")
                request.strategy = .fail
                do { try BGTaskScheduler.shared.submit(request); submitted = true } catch { }
            }
            scheduleRestore()
        }
        report()
        return id
    }
    func update(_ id: UUID, _ fraction: Double) {
        guard jobs[id] != nil, fraction.isFinite else { return }
        jobs[id]?.fraction = min(1, max(0, fraction))
        report()
    }
    func end(_ id: UUID) {
        jobs.removeValue(forKey: id)
        if jobs.isEmpty { finishTickets(success: !suspended) } else { report() }
    }
    private func report() {
        guard let continued, let first = jobs.values.first else { return }
        continued.progress.totalUnitCount = Int64(jobs.count * 1000)
        continued.progress.completedUnitCount = jobs.values.reduce(0) { $0 + Int64(1000 * $1.fraction) }
        if continued.title != first.title { continued.updateTitle(first.title, subtitle: "En cours") }
    }
    private func expire() {
        suspended = true
        for job in Array(jobs.values) { job.suspend() }
        finishTickets(success: false)
        scheduleRestore()
    }
    private func endFallback() {
        if fallback != .invalid { UIApplication.shared.endBackgroundTask(fallback); fallback = .invalid }
    }
    private func finishTickets(success: Bool) {
        continued?.setTaskCompleted(success: success)
        maintenance?.setTaskCompleted(success: success)
        if submitted && continued == nil { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: activeID) }
        continued = nil
        maintenance = nil
        submitted = false
        endFallback()
    }
}
