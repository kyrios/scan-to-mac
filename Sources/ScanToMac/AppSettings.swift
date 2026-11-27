import Foundation

enum AfterScan: String, CaseIterable, Codable, Identifiable {
    case nothing, reveal, open, mail

    var id: String { rawValue }
    var title: String {
        switch self {
        case .nothing: return "Just save"
        case .reveal: return "Show in Finder"
        case .open: return "Open file"
        case .mail: return "New e-mail"
        }
    }
}

struct ScanProfile: Codable, Equatable {
    var enabled: Bool
    var colorMode: ColorMode
    var dpi: Int
    var format: OutputFormat
    var ocr: Bool
    var after: AfterScan

    static func defaults(for function: ScanFunction) -> ScanProfile {
        switch function {
        case .file: return ScanProfile(enabled: true, colorMode: .gray, dpi: 300, format: .pdf, ocr: false, after: .nothing)
        case .ocr: return ScanProfile(enabled: true, colorMode: .gray, dpi: 300, format: .pdf, ocr: true, after: .nothing)
        case .image: return ScanProfile(enabled: true, colorMode: .color, dpi: 300, format: .jpeg, ocr: false, after: .open)
        case .email: return ScanProfile(enabled: true, colorMode: .color, dpi: 200, format: .pdf, ocr: false, after: .mail)
        }
    }
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    static let resolutions = [100, 200, 300, 600]

    private let defaults = UserDefaults.standard

    /// Name shown on the printer's display.
    @Published var displayName: String { didSet { defaults.set(displayName, forKey: "displayName") } }
    /// Printer host name or IP. Empty: find it with Bonjour.
    @Published var printerHost: String { didSet { defaults.set(printerHost, forKey: "printerHost") } }
    @Published var outputFolder: URL { didSet { defaults.set(outputFolder.path, forKey: "outputFolder") } }
    @Published var paper: PaperSize { didSet { defaults.set(paper.rawValue, forKey: "paper") } }
    @Published var paused: Bool { didSet { defaults.set(paused, forKey: "paused") } }
    /// Scan automatically when paper is put into the feeder (no button press).
    @Published var autoScanFeeder: Bool { didSet { defaults.set(autoScanFeeder, forKey: "autoScanFeeder") } }
    @Published var autoScanFunction: ScanFunction {
        didSet { defaults.set(autoScanFunction.rawValue, forKey: "autoScanFunction") }
    }
    /// Seconds to wait after the paper arrives, so a stack can be finished or a button pressed.
    @Published var autoScanDelay: Int { didSet { defaults.set(autoScanDelay, forKey: "autoScanDelay") } }
    /// Shell command run (via zsh -lc) after scans were saved, e.g. to file them.
    @Published var afterScanCommand: String { didSet { defaults.set(afterScanCommand, forKey: "afterScanCommand") } }
    /// Seconds to wait after the last saved scan before running it (batches several letters).
    @Published var afterScanDelay: Int { didSet { defaults.set(afterScanDelay, forKey: "afterScanDelay") } }
    @Published var profiles: [ScanFunction: ScanProfile] {
        didSet {
            let byName = Dictionary(uniqueKeysWithValues: profiles.map { ($0.key.rawValue, $0.value) })
            defaults.set(try? JSONEncoder().encode(byName), forKey: "profiles")
        }
    }

    private init() {
        let fallbackName = PushScanProtocol.sanitizeName(Host.current().localizedName ?? "Mac")
        displayName = defaults.string(forKey: "displayName") ?? (fallbackName.isEmpty ? "Mac" : fallbackName)
        printerHost = defaults.string(forKey: "printerHost") ?? ""
        outputFolder = defaults.string(forKey: "outputFolder").map { URL(fileURLWithPath: $0) }
            ?? AppSettings.defaultFolder()
        paper = defaults.string(forKey: "paper").flatMap(PaperSize.init(rawValue:))
            ?? (Locale.current.region?.identifier == "US" ? .letter : .a4)
        paused = defaults.bool(forKey: "paused")
        autoScanFeeder = defaults.bool(forKey: "autoScanFeeder")
        autoScanFunction = defaults.string(forKey: "autoScanFunction").flatMap(ScanFunction.init(rawValue:)) ?? .file
        autoScanDelay = defaults.object(forKey: "autoScanDelay") as? Int ?? 5
        afterScanCommand = defaults.string(forKey: "afterScanCommand") ?? ""
        afterScanDelay = defaults.object(forKey: "afterScanDelay") as? Int ?? 120

        var loaded: [ScanFunction: ScanProfile] = [:]
        if let data = defaults.data(forKey: "profiles"),
           let byName = try? JSONDecoder().decode([String: ScanProfile].self, from: data) {
            for (name, profile) in byName {
                if let function = ScanFunction(rawValue: name) { loaded[function] = profile }
            }
        }
        for function in ScanFunction.allCases where loaded[function] == nil {
            loaded[function] = .defaults(for: function)
        }
        profiles = loaded
    }

    func profile(_ function: ScanFunction) -> ScanProfile {
        profiles[function] ?? .defaults(for: function)
    }

    var enabledFunctions: [ScanFunction] {
        ScanFunction.allCases.filter { profile($0).enabled }
    }

    private static func defaultFolder() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Documents/Scans")
    }
}
