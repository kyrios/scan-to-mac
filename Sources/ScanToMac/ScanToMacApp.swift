import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

@main
struct ScanToMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var service = ScanService.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent()
        } label: {
            Image(systemName: menuIcon)
        }

        Window("ScanToMac Settings", id: "settings") {
            SettingsView()
        }
        .windowResizability(.contentSize)
    }

    private var menuIcon: String {
        switch service.phase {
        case .scanning: return "scanner.fill"
        case .failed: return "exclamationmark.triangle"
        default: return service.settings.paused ? "pause.circle" : "scanner"
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        // First launch: start at login, replacing Brother's helper. The Settings
        // toggle can turn it off; this runs only once.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "loginItemConfigured") {
            do {
                try SMAppService.mainApp.register()
                ActivityLog.write("Added to login items")
            } catch {
                ActivityLog.write("Could not add to login items: \(error.localizedDescription)")
            }
            defaults.set(true, forKey: "loginItemConfigured")
        }
        Task { @MainActor in ScanService.shared.start() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let path = response.notification.request.content.userInfo["file"] as? String {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        completionHandler()
    }
}

struct MenuContent: View {
    @ObservedObject private var service = ScanService.shared
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(statusLine)
        Text(service.registration)

        Divider()

        Menu("Scan now from this Mac") {
            ForEach(ScanFunction.allCases) { function in
                Button(function.title) { Task { await service.runScan(function) } }
            }
        }
        .disabled(service.isScanning)

        if !service.recent.isEmpty {
            Menu("Recent scans") {
                ForEach(service.recent, id: \.self) { url in
                    Button(url.lastPathComponent) { NSWorkspace.shared.open(url) }
                }
            }
        }
        Button("Open scans folder") { NSWorkspace.shared.open(settings.outputFolder) }
        Button("Show log") { NSWorkspace.shared.open(ActivityLog.url) }

        Divider()

        if let seconds = service.autoScanCountdown {
            Button("Cancel feeder scan (starts in \(seconds) s)") { service.cancelAutoScan() }
        }
        Toggle("Auto-scan when paper is in the feeder", isOn: $settings.autoScanFeeder)
        Toggle("Pause", isOn: $settings.paused)
        Button("Settings…") {
            openWindow(id: "settings")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut(",")
        Button("Quit ScanToMac") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var statusLine: String {
        switch service.phase {
        case .starting: return "Starting…"
        case .ready: return settings.paused ? "Paused" : "Ready – press Scan on the printer"
        case .scanning(let text): return text
        case .failed(let text): return "⚠︎ \(text)"
        }
    }
}

struct SettingsView: View {
    @ObservedObject private var service = ScanService.shared
    @ObservedObject private var settings = AppSettings.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Printer") {
                TextField("Name on the printer", text: $settings.displayName,
                          prompt: Text("max. 15 characters"))
                TextField("Printer address", text: $settings.printerHost,
                          prompt: Text(service.discovered.first.map { "auto: \($0.host)" } ?? "auto (Bonjour)"))
                LabeledContent("Status") {
                    Text(service.registration).foregroundStyle(.secondary)
                }
                Button("Register now") { service.register() }
            }

            Section("Saving") {
                LabeledContent("Folder") {
                    HStack {
                        Text(settings.outputFolder.path).lineLimit(1).truncationMode(.middle)
                        Button("Choose…", action: chooseFolder)
                    }
                }
                Picker("Paper size", selection: $settings.paper) {
                    ForEach(PaperSize.allCases) { Text($0.title).tag($0) }
                }
            }

            Section {
                ForEach(ScanFunction.allCases) { function in
                    ProfileRow(function: function, profile: profileBinding(function))
                }
            } header: {
                Text("Scan targets on the printer")
            } footer: {
                Text("Each enabled target appears on the printer under Scan → to PC.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Scan when paper is put into the feeder", isOn: $settings.autoScanFeeder)
                if settings.autoScanFeeder {
                    Picker("Scan as", selection: $settings.autoScanFunction) {
                        ForEach(ScanFunction.allCases) { Text($0.title).tag($0) }
                    }
                    Stepper("Start after \(settings.autoScanDelay) s", value: $settings.autoScanDelay, in: 2...30)
                }
            } header: {
                Text("Feeder")
            } footer: {
                Text("Pressing a button on the printer during the wait cancels the auto-scan. "
                     + "Turn this off before copying from the feeder, or the Mac takes the pages.")
                    .foregroundStyle(.secondary)
            }

            Section {
                TextField("Command", text: $settings.afterScanCommand,
                          prompt: Text("e.g. a script or claude --bg …"), axis: .vertical)
                    .lineLimit(2...5)
                    .font(.system(.body, design: .monospaced))
                Stepper("Run \(settings.afterScanDelay) s after the last scan",
                        value: $settings.afterScanDelay, in: 10...1800, step: 10)
            } header: {
                Text("After scanning")
            } footer: {
                Text("Runs in a login shell once scans were saved; more scans during the wait are "
                     + "handled by the same run, and it runs at most every 10 minutes. Output goes to the log.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in setLaunchAtLogin(enabled) }
                if let loginError { Text(loginError).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func profileBinding(_ function: ScanFunction) -> Binding<ScanProfile> {
        Binding(get: { settings.profile(function) },
                set: { settings.profiles[function] = $0 })
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = settings.outputFolder
        if panel.runModal() == .OK, let url = panel.url { settings.outputFolder = url }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

struct ProfileRow: View {
    let function: ScanFunction
    @Binding var profile: ScanProfile

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(function.title, isOn: $profile.enabled).font(.headline)
            if profile.enabled {
                HStack {
                    Picker("", selection: $profile.colorMode) {
                        ForEach(ColorMode.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("", selection: $profile.dpi) {
                        ForEach(AppSettings.resolutions, id: \.self) { Text("\($0) dpi").tag($0) }
                    }
                    Picker("", selection: $profile.format) {
                        ForEach(OutputFormat.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("", selection: $profile.after) {
                        ForEach(AfterScan.allCases) { Text($0.title).tag($0) }
                    }
                }
                .labelsHidden()
                if profile.format == .pdf {
                    Toggle("Searchable PDF (text recognition)", isOn: $profile.ocr)
                }
            }
        }
        .padding(.vertical, 2)
    }
}
