import Foundation

/// A user-editable rule: a link whose full URL matches `pattern` (case-insensitive)
/// is treated as a meeting link and labelled `name` in the menu.
struct LinkPattern: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var pattern: String
    var enabled = true
}

/// Persisted settings. The on-disk format is versioned by `version`; bump
/// `Settings.currentVersion` and add a migration step in `SettingsStore.load`
/// whenever a change would make an older file decode incorrectly.
struct Settings: Codable, Equatable {
    static let currentVersion = 2

    var version = Settings.currentVersion
    var linkPatterns: [LinkPattern]
    var openZoomInApp: Bool
    /// Calendars MeetBar doesn't search (EKCalendar.calendarIdentifier). Stored as
    /// exclusions so newly added calendars are searched by default.
    var excludedCalendarIDs: [String] = []
    /// Play a sound while the menu bar item flashes red.
    var beepWhileAlerting = true

    /// Default patterns first shipped in format 2. Upgrading a format 1 file adds
    /// any of these it lacks (see `addingMissingPatterns`).
    static let patternsAddedInVersion2 = [
        LinkPattern(name: "Google Docs", pattern: #"^https://docs\.google\.com/"#),
        LinkPattern(name: "Google Drive", pattern: #"^https://drive\.google\.com/"#),
        LinkPattern(name: "OneDrive", pattern: #"^https://(onedrive\.live\.com|1drv\.ms)/"#),
        LinkPattern(name: "SharePoint", pattern: #"^https://[^/?#]+\.sharepoint\.com/"#),
    ]

    static let teamsPattern = #"^https?://([^/?#]*\.)?(teams\.microsoft\.com(/[^?#]*meetup-join|/meet/)|teams\.live\.com/meet/)"#
    /// Format 1's Teams default, which also matched the organizer-only
    /// /meetingOptions page. Upgrading replaces it unless the user edited it.
    static let teamsPatternVersion1 = #"^https?://([^/?#]*\.)?(teams\.microsoft\.com(/[^?#]*meetup-join|/meet)|teams\.live\.com/meet)"#

    static let defaults = Settings(
        linkPatterns: ([
            LinkPattern(name: "Chime", pattern: #"^https?://([^/?#]*\.)?chime\.aws([/?#:]|$)"#),
            LinkPattern(name: "FaceTime", pattern: #"^https?://facetime\.apple\.com/join"#),
            LinkPattern(name: "Meet", pattern: #"^https?://meet\.google\.com/[^/?#]+"#),
            LinkPattern(name: "Teams", pattern: teamsPattern),
            LinkPattern(name: "Webex", pattern: #"^https?://([^/?#]*\.)?webex\.com(/[^?#]*)?/(meet|j\.php|join)"#),
            LinkPattern(name: "Whereby", pattern: #"^https?://([^/?#]*\.)?whereby\.com/[^/?#]+"#),
            LinkPattern(name: "Zoom", pattern: #"^https?://([^/?#]*\.)?(zoom\.us|zoomgov\.com)/(j|my|w|s)/"#),
        ] + patternsAddedInVersion2).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
        openZoomInApp: true)

    /// Appends each of `patterns` unless one with the same name (ignoring case) or
    /// the same regex is already present, so user edits and renames are respected.
    func replacingPattern(_ old: String, with new: String) -> Settings {
        var result = self
        for i in result.linkPatterns.indices where result.linkPatterns[i].pattern == old {
            result.linkPatterns[i].pattern = new
        }
        return result
    }

    func addingMissingPatterns(_ patterns: [LinkPattern]) -> Settings {
        var result = self
        for p in patterns where !result.linkPatterns.contains(where: {
            $0.name.caseInsensitiveCompare(p.name) == .orderedSame || $0.pattern == p.pattern
        }) {
            result.linkPatterns.append(p)
        }
        return result
    }

    init(linkPatterns: [LinkPattern], openZoomInApp: Bool) {
        self.linkPatterns = linkPatterns
        self.openZoomInApp = openZoomInApp
    }

    // Missing keys fall back to defaults, so hand-edited files with omissions still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        linkPatterns = try c.decodeIfPresent([LinkPattern].self, forKey: .linkPatterns) ?? Settings.defaults.linkPatterns
        openZoomInApp = try c.decodeIfPresent(Bool.self, forKey: .openZoomInApp) ?? Settings.defaults.openZoomInApp
        excludedCalendarIDs = try c.decodeIfPresent([String].self, forKey: .excludedCalendarIDs) ?? []
        beepWhileAlerting = try c.decodeIfPresent(Bool.self, forKey: .beepWhileAlerting) ?? true
    }
}

extension LinkPattern {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        pattern = try c.decode(String.self, forKey: .pattern)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    nonisolated static let defaultFileURL: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MeetBar/settings.json")

    @Published var settings: Settings {
        didSet {
            guard settings != oldValue else { return }
            save()
            onChange?()
        }
    }

    /// Set when the file on disk couldn't be used. The app then runs on defaults
    /// and never writes, so a newer or hand-edited file isn't clobbered.
    @Published private(set) var loadProblem: String?

    var onChange: (() -> Void)?
    let fileURL: URL

    init(fileURL: URL = SettingsStore.defaultFileURL) {
        self.fileURL = fileURL
        let (settings, problem, upgradedFrom) = Self.load(from: fileURL)
        self.settings = settings
        self.loadProblem = problem
        if let upgradedFrom {
            // Keep the old file for anyone who goes back to an older MeetBar.
            let backup = fileURL.deletingPathExtension().appendingPathExtension("v\(upgradedFrom).json")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.copyItem(at: fileURL, to: backup)
            }
            save()
        } else if problem == nil && !FileManager.default.fileExists(atPath: fileURL.path) {
            save()
        }
    }

    /// Returns the settings to use, a problem to report (in which case the file
    /// must not be written), and the format version the file was upgraded from.
    private static func load(from fileURL: URL) -> (Settings, String?, Int?) {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return (.defaults, nil, nil)
        } catch {
            return (.defaults, "Couldn't read the settings file: \(error.localizedDescription)", nil)
        }

        struct VersionProbe: Decodable { let version: Int }
        let version: Int
        do {
            version = try JSONDecoder().decode(VersionProbe.self, from: data).version
        } catch {
            return (.defaults, "The settings file isn't valid (\(Self.describe(error))).", nil)
        }

        if version > Settings.currentVersion {
            return (.defaults, "The settings file is from a newer version of MeetBar (format \(version); this copy understands up to \(Settings.currentVersion)).", nil)
        }

        var settings: Settings
        do {
            settings = try JSONDecoder().decode(Settings.self, from: data)
        } catch {
            return (.defaults, "The settings file isn't valid (\(Self.describe(error))).", nil)
        }

        // Upgrade older formats one version at a time. Formats so far share one
        // JSON shape, so each step works on the decoded settings; a step that
        // changes the shape would need to rewrite `data` before the decode above.
        if version < 2 {
            settings = settings
                .replacingPattern(Settings.teamsPatternVersion1, with: Settings.teamsPattern)
                .addingMissingPatterns(Settings.patternsAddedInVersion2)
        }
        settings.version = Settings.currentVersion
        return (settings, nil, version < Settings.currentVersion ? version : nil)
    }

    private static func describe(_ error: Error) -> String {
        switch error as? DecodingError {
        case .keyNotFound(let key, let ctx):
            return "missing \"\(key.stringValue)\"" + path(ctx)
        case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx):
            return "wrong value" + path(ctx)
        case .dataCorrupted(let ctx):
            return ctx.debugDescription
        default:
            return error.localizedDescription
        }
    }

    private static func path(_ ctx: DecodingError.Context) -> String {
        let p = ctx.codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        return p.isEmpty ? "" : " at \(p)"
    }

    private func save() {
        guard loadProblem == nil else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(settings).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("MeetBar: failed to save settings: \(error)")
        }
    }

    /// Moves the unusable file aside and starts fresh from the defaults.
    func replaceUnusableFileWithDefaults() {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = fileURL.deletingPathExtension().appendingPathExtension("backup-\(stamp).json")
        try? FileManager.default.moveItem(at: fileURL, to: backup)
        loadProblem = nil
        settings = .defaults
        save()
        onChange?()
    }

    func restoreDefaultPatterns() {
        settings.linkPatterns = Settings.defaults.linkPatterns
        sortPatternsByName()
    }

    func toggleCalendar(_ id: String) {
        if let i = settings.excludedCalendarIDs.firstIndex(of: id) {
            settings.excludedCalendarIDs.remove(at: i)
        } else {
            settings.excludedCalendarIDs.append(id)
        }
    }

    /// Patterns are kept in name order; when several match a link, the first wins.
    func sortPatternsByName() {
        settings.linkPatterns.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
