import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private let store: SettingsStore
    private let ui = SettingsViewState()

    init(store: SettingsStore) {
        self.store = store
    }

    func show() {
        store.sortPatternsByName()
        ui.refreshLaunchAtLogin()
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(
                rootView: SettingsView(store: store, ui: ui)))
            w.title = "MeetBar Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 720, height: 560))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

/// The window's own transient state. (SwiftUI's @State needs a compiler plugin
/// that ships only with Xcode, not the Command Line Tools this builds with.)
@MainActor
final class SettingsViewState: ObservableObject {
    @Published var testLink = ""
    @Published var confirmRestore = false
    /// Mirrors macOS's login item state, which lives outside the settings file.
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var loginItemError: String?

    func refreshLaunchAtLogin() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
        }
        refreshLaunchAtLogin()
    }
}

struct SettingsView: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var ui: SettingsViewState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let problem = store.loadProblem {
                problemBanner(problem)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Launch MeetBar at login", isOn: Binding(
                    get: { ui.launchAtLogin },
                    set: { ui.setLaunchAtLogin($0) }))
                if let error = ui.loginItemError {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
            }

            Divider()

            Group {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Link patterns").font(.headline)
                    Text("Links in an event's URL, location or notes that match one of these regular expressions (case-insensitive) can be opened from the menu, labelled with the pattern's name. If several patterns match one link, the first in this list wins. The list is sorted by name each time Settings opens.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                List {
                    ForEach($store.settings.linkPatterns) { $pattern in
                        PatternRow(pattern: $pattern) {
                            store.settings.linkPatterns.removeAll { $0.id == pattern.id }
                        }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(minHeight: 200)

                HStack {
                    Button("Add Pattern") {
                        store.settings.linkPatterns.append(LinkPattern(name: "New", pattern: #"^https://example\.com/meet/"#))
                    }
                    Spacer()
                    Button("Restore Default Patterns…") { ui.confirmRestore = true }
                }

                testSection

                Divider()

                Toggle("Open Zoom join links in the Zoom app (when installed)", isOn: $store.settings.openZoomInApp)
                Toggle("Beep while the menu bar item flashes red (until you open the menu)", isOn: $store.settings.beepWhileAlerting)
            }
            .disabled(store.loadProblem != nil)

            Divider()

            HStack {
                Text(store.fileURL.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([store.fileURL])
                }
            }
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 480)
        .confirmationDialog("Replace your patterns with the defaults?", isPresented: $ui.confirmRestore) {
            Button("Restore Defaults", role: .destructive) { store.restoreDefaultPatterns() }
        } message: {
            Text("Your custom patterns will be removed.")
        }
    }

    private var testSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Test a link").font(.headline)
            TextField("Paste a meeting link to see which pattern matches", text: $ui.testLink)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
            let trimmed = ui.testLink.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let name = LinkMatcher(patterns: store.settings.linkPatterns).service(for: trimmed) {
                    Label("Matches \"\(name)\"", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Label("No enabled pattern matches", systemImage: "xmark.circle.fill").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func problemBanner(_ problem: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 6) {
                Text(problem).fixedSize(horizontal: false, vertical: true)
                Text("MeetBar is using its built-in defaults and won't change the file. Fix the file and relaunch MeetBar, or move it aside and start fresh.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Back Up File and Use Defaults") { store.replaceUnusableFileWithDefaults() }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.12)))
    }
}

private struct PatternRow: View {
    @Binding var pattern: LinkPattern
    let onDelete: () -> Void

    private var regexError: String? {
        do {
            _ = try NSRegularExpression(pattern: pattern.pattern)
            return nil
        } catch {
            return "Not a valid regular expression; this pattern is ignored."
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Toggle("", isOn: $pattern.enabled).labelsHidden().help("Use this pattern")
            TextField("Name", text: $pattern.name)
                .frame(width: 110)
            TextField("Regular expression", text: $pattern.pattern)
                .font(.body.monospaced())
                .foregroundStyle(regexError == nil ? Color.primary : Color.red)
            if let regexError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .help(regexError)
            }
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete pattern")
        }
        .padding(.vertical, 2)
    }
}
