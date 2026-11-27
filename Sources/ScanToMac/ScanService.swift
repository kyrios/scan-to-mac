import AppKit
import Combine
import Foundation
import Network
import UserNotifications
import os

/// Ties it together: keeps this Mac registered on the printer, waits for the
/// button, fetches the pages and saves them.
@MainActor
final class ScanService: ObservableObject {
    static let shared = ScanService()

    enum Phase: Equatable {
        case starting
        case ready
        case scanning(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .starting
    @Published private(set) var registration = "Not registered yet"
    @Published private(set) var discovered: [PrinterDiscovery.Printer] = []
    @Published private(set) var recent: [URL] = []
    /// Seconds until the feeder auto-scan starts, while it is counting down.
    @Published private(set) var autoScanCountdown: Int?

    let settings = AppSettings.shared
    private let log = Logger(subsystem: "de.philippsolutions.scantomac", category: "service")
    private let listener = PushScanListener()
    private let discovery = PrinterDiscovery()
    private let pathMonitor = NWPathMonitor()
    private var refreshTimer: Timer?
    private var registerTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private var busy = false
    private var started = false
    private var feederTimer: Timer?
    private var feederLoaded: Bool?
    private var feederPolling = false
    private var autoScanTask: Task<Void, Never>?
    private var afterScanTask: Task<Void, Never>?
    private var lastAfterScanRun: Date?
    /// Never start the after-scan command more often than this.
    private let afterScanMinInterval: TimeInterval = 600

    /// The printer to talk to: the configured host, else the first one Bonjour found.
    var printerHost: String? {
        let manual = settings.printerHost.trimmingCharacters(in: .whitespaces)
        return manual.isEmpty ? discovered.first?.host : manual
    }

    var isScanning: Bool {
        if case .scanning = phase { return true }
        return false
    }

    func start() {
        guard !started else { return }
        started = true

        listener.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        do {
            try listener.start()
        } catch {
            phase = .failed(error.localizedDescription)
            ActivityLog.write("Cannot listen: \(error.localizedDescription)")
        }
        ActivityLog.write("Started")

        discovery.onChange = { [weak self] printers in
            Task { @MainActor in
                guard let self else { return }
                let hadNone = self.discovered.isEmpty
                if printers != self.discovered {
                    ActivityLog.write("Printers found: \(printers.map { "\($0.name) @ \($0.host)" })")
                }
                self.discovered = printers
                if hadNone, !printers.isEmpty { self.register() }
            }
        }
        discovery.start()

        // A new or lost network interface can change the address the printer must use.
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.scheduleRegister(after: 2) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "scantomac.path"))

        // Name, enabled functions or printer changed: register again.
        Publishers.Merge4(
            settings.$displayName.map { _ in () },
            settings.$printerHost.map { _ in () },
            settings.$profiles.map { _ in () },
            settings.$paused.map { _ in () }
        )
        .dropFirst(4)
        .debounce(for: .seconds(1), scheduler: RunLoop.main)
        .sink { [weak self] in self?.register() }
        .store(in: &cancellables)

        refreshTimer = Timer.scheduledTimer(withTimeInterval: PushScanProtocol.refreshInterval, repeats: true) { _ in
            Task { @MainActor in ScanService.shared.register() }
        }

        Publishers.CombineLatest(settings.$autoScanFeeder, settings.$paused)
            .sink { [weak self] enabled, paused in self?.watchFeeder(enabled && !paused) }
            .store(in: &cancellables)

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        if case .starting = phase { phase = .ready }
        register()
    }

    // MARK: Registration

    private func scheduleRegister(after seconds: Double) {
        registerTask?.cancel()
        registerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.register()
        }
    }

    func register() {
        guard !settings.paused else {
            registration = "Paused – the printer forgets this Mac within 6 minutes"
            return
        }
        guard let host = printerHost else {
            registration = "Looking for the printer…"
            return
        }
        let name = PushScanProtocol.sanitizeName(settings.displayName)
        let functions = settings.enabledFunctions
        guard !name.isEmpty, !functions.isEmpty else {
            registration = name.isEmpty ? "Set a name for this Mac" : "No scan target enabled"
            return
        }

        Task.detached(priority: .utility) {
            var localIP = ""
            var failure: Error?
            do {
                // The HOST must be the address the printer reaches this Mac on.
                // With two interfaces on one subnet, only the routing table knows.
                localIP = try SNMP.localAddressToward(host: host)
                for function in functions {
                    try SNMP.set(host: host, community: PushScanProtocol.community,
                                 oid: PushScanProtocol.registrationOID,
                                 value: PushScanProtocol.registration(user: name, function: function, host: localIP))
                }
            } catch {
                failure = error
            }
            let message: String
            if let failure {
                message = "Registration failed: \(failure.localizedDescription)"
            } else {
                let time = Date().formatted(date: .omitted, time: .shortened)
                message = "Registered as “\(name)” (\(localIP)) at \(time)"
            }
            ActivityLog.write(message + " [\(functions.map(\.rawValue).joined(separator: ","))] on \(host)")
            await MainActor.run { ScanService.shared.registration = message }
        }
    }

    // MARK: Scanning

    private func handle(_ event: PushScanEvent) {
        guard !settings.paused else { return }
        let own = PushScanProtocol.sanitizeName(settings.displayName)
        ActivityLog.write("Button pressed: \(event.fields["FUNC"] ?? "?") for \(event.user)")
        guard event.user == own else {
            ActivityLog.write("Ignored: event is for \(event.user), this Mac is \(own)")
            return
        }
        guard let function = event.function else { return }
        cancelAutoScan() // the button wins over a pending feeder auto-scan
        Task { await runScan(function, start: .push) }
    }

    func runScan(_ function: ScanFunction, start: BrotherScanClient.Start = .fromMac) async {
        guard !busy else { return }
        guard let host = printerHost else {
            phase = .failed("No printer found")
            return
        }
        busy = true
        defer { busy = false }

        let profile = settings.profile(function)
        let folder = settings.outputFolder
        let paper = settings.paper
        phase = .scanning("Starting \(function.title) scan…")
        do {
            let trigger = start == .push ? "button" : start == .feeder ? "paper in feeder" : "from Mac"
            ActivityLog.write("Scanning \(function.rawValue) (\(trigger)), "
                              + "\(profile.colorMode.title), \(profile.dpi) dpi")
            let pages = try await Task.detached(priority: .userInitiated) {
                try BrotherScanClient(host: host).scan(start: start, dpi: profile.dpi, paper: paper) { done in
                    Task { @MainActor in ScanService.shared.phase = .scanning("Scanning page \(done + 1)…") }
                }
            }.value
            guard !pages.isEmpty else { throw BrotherScanError.unexpected("no pages") }

            phase = .scanning(profile.ocr ? "Recognizing text…" : "Saving…")
            let urls = try await Task.detached(priority: .userInitiated) {
                try OutputWriter.write(pages: pages, format: profile.format, ocr: profile.ocr,
                                       grayscale: profile.colorMode == .gray, dpi: profile.dpi, folder: folder)
            }.value

            ActivityLog.write("Saved \(pages.count) page(s): \(urls.map(\.path).joined(separator: ", "))")
            recent.insert(contentsOf: urls, at: 0)
            recent = Array(recent.prefix(8))
            phase = .ready
            notify(title: "Scan saved",
                   body: "\(pages.count) page\(pages.count == 1 ? "" : "s") → \(urls[0].lastPathComponent)",
                   file: urls[0])
            perform(profile.after, on: urls)
            scheduleAfterScanCommand()
        } catch {
            ActivityLog.write("Scan failed: \(error.localizedDescription)")
            phase = .failed(error.localizedDescription)
            notify(title: "Scan failed", body: error.localizedDescription, file: nil)
        }
    }

    // MARK: After-scan command

    /// Debounced: each saved scan restarts the wait, so a batch triggers one run.
    private func scheduleAfterScanCommand() {
        let command = settings.afterScanCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        afterScanTask?.cancel()
        var wait = TimeInterval(max(10, settings.afterScanDelay))
        if let last = lastAfterScanRun {
            wait = max(wait, afterScanMinInterval - Date().timeIntervalSince(last))
        }
        afterScanTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.lastAfterScanRun = Date()
            self.afterScanTask = nil
            await Self.runAfterScan(command)
        }
    }

    nonisolated private static func runAfterScan(_ command: String) async {
        ActivityLog.write("Running after-scan command")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command] // login shell: PATH as in Terminal
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            ActivityLog.write("After-scan command could not start: \(error.localizedDescription)")
            return
        }
        let output = await Task.detached {
            String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }.value
        process.waitUntilExit()
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        ActivityLog.write("After-scan command exited \(process.terminationStatus)"
                          + (trimmed.isEmpty ? "" : ": \(trimmed.prefix(500))"))
    }

    // MARK: Feeder auto-scan

    private func watchFeeder(_ enabled: Bool) {
        feederTimer?.invalidate()
        feederTimer = nil
        feederLoaded = nil
        cancelAutoScan()
        guard enabled else { return }
        ActivityLog.write("Watching the feeder for paper")
        feederTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in await ScanService.shared.pollFeeder() }
        }
    }

    private func pollFeeder() async {
        guard !busy, !feederPolling, let host = printerHost else { return }
        feederPolling = true
        defer { feederPolling = false }
        guard let status = try? await ESCLClient(host: host).status() else { return }
        let loaded = status.adf.contains("Loaded")
        let wasLoaded = feederLoaded
        feederLoaded = loaded
        if !loaded {
            cancelAutoScan()
        } else if wasLoaded == false, autoScanTask == nil {
            // Only on the change empty → loaded: paper already lying there at
            // startup, or left over after a scan, is not a request.
            startAutoScanCountdown()
        }
    }

    private func startAutoScanCountdown() {
        let function = settings.autoScanFunction
        let delay = max(1, settings.autoScanDelay)
        ActivityLog.write("Paper in the feeder: \(function.rawValue) scan in \(delay) s")
        autoScanTask = Task { [weak self] in
            for remaining in stride(from: delay, to: 0, by: -1) {
                self?.autoScanCountdown = remaining
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
            }
            guard let self else { return }
            self.autoScanCountdown = nil
            await self.runScan(function, start: .feeder)
            self.autoScanTask = nil
        }
    }

    func cancelAutoScan() {
        guard autoScanTask != nil else { return }
        if autoScanCountdown != nil { ActivityLog.write("Feeder auto-scan cancelled") }
        autoScanTask?.cancel()
        autoScanTask = nil
        autoScanCountdown = nil
    }

    private func perform(_ action: AfterScan, on urls: [URL]) {
        switch action {
        case .nothing:
            break
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        case .open:
            urls.forEach { NSWorkspace.shared.open($0) }
        case .mail:
            NSSharingService(named: .composeEmail)?.perform(withItems: urls)
        }
    }

    private func notify(title: String, body: String, file: URL?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let file { content.userInfo = ["file": file.path] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func clearError() {
        if case .failed = phase { phase = .ready }
    }
}
