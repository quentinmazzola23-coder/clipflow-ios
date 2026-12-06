import SwiftUI

enum UsageScreen: String, Codable, CaseIterable {
    case editor = "Timeline", montage = "Montage", library = "Musique", projects = "Projets"
    case rushes = "Rushs", review = "Relecture", exports = "Exports", settings = "Réglages"
    case overlays = "Incrustations", clips = "Clips", storage = "Stockage"
}

enum UsageCommand: String {
    case play = "Lecture / pause", previous = "Rush précédent", next = "Rush suivant"
    case duration = "Régler la durée", validate = "Valider", select = "Sélectionner"
    case importMedia = "Importer", export = "Exporter", preview = "Aperçu", density = "Densité"
    case sort = "Trier", pause = "Pause", resume = "Reprendre", open = "Ouvrir", create = "Créer"
    case close = "Fermer"
    case frame = "Image par image", loop = "Boucle", slow = "Ralenti", grid = "Grille"
}

struct UsageTotals: Codable {
    static let columns = 8, rows = 12
    var cells = Array(repeating: 0, count: columns * rows)
    var commands: [String: Int] = [:]
    static func index(point: CGPoint, in rect: CGRect) -> Int? {
        guard rect.width > 0, rect.height > 0, point.x >= rect.minX, point.x < rect.maxX,
              point.y >= rect.minY, point.y < rect.maxY else { return nil }
        return Int((point.y - rect.minY) / rect.height * CGFloat(rows)) * columns
            + Int((point.x - rect.minX) / rect.width * CGFloat(columns))
    }
}

@Observable @MainActor
final class UsageStatistics {
    static let shared = UsageStatistics()
    let defaults: UserDefaults
    private let file: URL
    private(set) var totals: [String: UsageTotals] = [:]
    private var flush: Task<Void, Never>?
    init(defaults: UserDefaults = .standard, file: URL = StorageManager.applicationSupportDirectory.appendingPathComponent("usage-aggregate.json")) {
        self.defaults = defaults
        self.file = file
        if let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([String: UsageTotals].self, from: data) {
            totals = saved.filter { UsageScreen(rawValue: $0.key) != nil && $0.value.cells.count == UsageTotals.columns * UsageTotals.rows }
        }
    }
    private var enabled: Bool { defaults.bool(forKey: "devStatsEnabled") && defaults.bool(forKey: "usageEnabled") }
    func command(_ screen: UsageScreen, _ command: UsageCommand) {
        guard enabled else { return }
        totals[screen.rawValue, default: UsageTotals()].commands[command.rawValue, default: 0] += 1
        scheduleSave()
    }
    func touch(_ screen: UsageScreen, point: CGPoint, in rect: CGRect) {
        guard enabled, let index = UsageTotals.index(point: point, in: rect) else { return }
        totals[screen.rawValue, default: UsageTotals()].cells[index] += 1
        scheduleSave()
    }
    private func scheduleSave() {
        guard flush == nil else { return }
        flush = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { save() }
        }
    }
    func save() {
        flush?.cancel()
        flush = nil
        guard !totals.isEmpty else { return }
        if let data = try? JSONEncoder().encode(totals) {
            try? data.write(to: file, options: .atomic)
            StorageManager.excludeFromBackup(file)
        }
    }
    func reset() {
        flush?.cancel()
        flush = nil
        totals = [:]
        try? FileManager.default.removeItem(at: file)
    }
}

private struct UsageFrame: EnvironmentKey {
    static let defaultValue: CGRect = .zero
}
private extension EnvironmentValues {
    var usageFrame: CGRect {
        get { self[UsageFrame.self] }
        set { self[UsageFrame.self] = newValue }
    }
}
private struct UsageFrameModifier: ViewModifier {
    @State private var rect = CGRect.zero
    func body(content: Content) -> some View {
        content.environment(\.usageFrame, rect)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect = $0 }
    }
}
private struct AllowedTouchZone: ViewModifier {
    let screen: UsageScreen
    @Environment(\.usageFrame) private var rect
    @AppStorage("devStatsEnabled") private var developer = false
    @AppStorage("usageEnabled") private var collect = false
    func body(content: Content) -> some View {
        content.simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded {
            UsageStatistics.shared.touch(screen, point: $0.location, in: rect)
        }, isEnabled: developer && collect)
    }
}
extension View {
    func usageFrame() -> some View { modifier(UsageFrameModifier()) }
    func allowedTouches(_ screen: UsageScreen) -> some View { modifier(AllowedTouchZone(screen: screen)) }
}

struct UsagePanel: View {
    @State private var screen: UsageScreen = .editor
    @AppStorage("usageEnabled") private var collect = false
    var body: some View {
        Section("Utilisation locale") {
            Toggle("Enregistrer les interactions", isOn: $collect)
            Picker("Écran", selection: $screen) {
                ForEach(UsageScreen.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            let totals = UsageStatistics.shared.totals[screen.rawValue] ?? UsageTotals()
            Canvas { ctx, size in
                let w = size.width / CGFloat(UsageTotals.columns), h = size.height / CGFloat(UsageTotals.rows)
                let peak = Double(max(1, totals.cells.max() ?? 1))
                for (i, n) in totals.cells.enumerated() {
                    let rect = CGRect(x: CGFloat(i % UsageTotals.columns) * w, y: CGFloat(i / UsageTotals.columns) * h, width: w, height: h)
                    ctx.fill(Path(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 2), with: .color(n == 0 ? .secondary.opacity(0.13) : .orange.opacity(0.25 + 0.75 * Double(n) / peak)))
                }
            }.frame(height: 160).accessibilityLabel("Carte des zones touchées, \(totals.cells.reduce(0,+)) appuis")
            let ranked = totals.commands.keys.sorted { lhs, rhs in
                let left = totals.commands[lhs, default: 0]
                let right = totals.commands[rhs, default: 0]
                return left == right ? lhs < rhs : left > right
            }
            ForEach(ranked, id: \.self) { key in
                LabeledContent(key, value: "\(totals.commands[key] ?? 0)")
            }
            Button("Réinitialiser les statistiques", role: .destructive) { UsageStatistics.shared.reset() }
        }
    }
}
