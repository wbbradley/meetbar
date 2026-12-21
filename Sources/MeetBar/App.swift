import AppKit
import EventKit

@main
@MainActor
enum Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = EKEventStore()
    private let settingsStore = SettingsStore()
    private lazy var settingsWindow = SettingsWindowController(store: settingsStore)
    private lazy var matcher = LinkMatcher(patterns: settingsStore.settings.linkPatterns)
    private var statusItem: NSStatusItem!
    private var meetings: [Meeting] = []
    private var accessState: AccessState = .unknown
    private var tickTimer: Timer?
    /// What the status item currently shows, so unchanged ticks skip the redraw.
    private var lastRender: String?
    private var lastFetch = Date.distantPast
    /// Meetings whose alert was dismissed by opening the menu.
    private var acknowledged: Set<String> = []
    /// Meetings already under way at launch don't alert, so relaunching mid-meeting is quiet.
    private let launchDate = Date()
    private var lastBeep = Date.distantPast
    private let alertSound = NSSound(named: "Hero")

    private enum AccessState { case unknown, granted, denied }

    /// Show the meeting name in the menu bar this long before it starts.
    private let soonWindow: TimeInterval = 15 * 60
    /// Blink the menu bar item from this long before a meeting starts until the
    /// menu is opened or the meeting ends.
    private let alertWindow: TimeInterval = 2 * 60
    /// While blinking, beep this often (when enabled in settings).
    private let beepInterval: TimeInterval = 3
    /// Beeping starts this long before a meeting starts (flashing starts earlier).
    private let beepWindow: TimeInterval = 25
    /// Backstop re-read of the calendar; changes normally arrive via EKEventStoreChanged.
    private let fetchInterval: TimeInterval = 5 * 60


    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = RingIcon.image(progress: nil)
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        NSApp.mainMenu = Self.makeMainMenu()

        settingsStore.onChange = { [weak self] in
            guard let self else { return }
            self.matcher = LinkMatcher(patterns: self.settingsStore.settings.linkPatterns)
            self.refresh()
        }

        NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }

        store.requestFullAccessToEvents { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.accessState = granted ? .granted : .denied
                self.refresh()
            }
        }

        refresh()
    }

    // MARK: - Scheduling

    /// Wakes only when the display can change: a meeting entering the "soon" or
    /// alert window, starting or ending, the countdown's minute ticking over, or
    /// the backstop fetch. Ticks every half second only while blinking.
    private func scheduleNextTick(alerting: Bool, now: Date) {
        tickTimer?.invalidate()
        let t = now.timeIntervalSinceReferenceDate
        let delay: TimeInterval
        let tolerance: TimeInterval
        if alerting {
            delay = 0.5 - t.truncatingRemainder(dividingBy: 0.5)
            tolerance = 0.05
        } else {
            var times = [lastFetch.addingTimeInterval(fetchInterval)]
            for m in meetings {
                times += [m.start.addingTimeInterval(-soonWindow), m.start.addingTimeInterval(-alertWindow), m.start, m.end]
            }
            if let next = meetings.first(where: { $0.start > now }) {
                let remaining = next.start.timeIntervalSince(now)
                if remaining <= soonWindow {
                    // "in Nm" rounds up, so it changes each time remaining crosses a whole minute.
                    let shownMinutes = (remaining / 60).rounded(.up)
                    times.append(now.addingTimeInterval(remaining - (shownMinutes - 1) * 60))
                }
            }
            let soonest = times.filter { $0 > now }.min() ?? now.addingTimeInterval(fetchInterval)
            delay = soonest.timeIntervalSince(now) + 0.05
            tolerance = min(1, delay * 0.1)
        }
        let timer = Timer(timeInterval: max(delay, 0.05), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if Date().timeIntervalSince(self.lastFetch) >= self.fetchInterval {
                    self.refresh()
                } else {
                    self.updateStatusTitle()
                }
            }
        }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    // MARK: - Data

    private func refresh() {
        if accessState == .granted {
            let excluded = Set(settingsStore.settings.excludedCalendarIDs)
            let calendars = store.calendars(for: .event).filter { !excluded.contains($0.calendarIdentifier) }
            meetings = MeetingFinder.upcoming(store: store, calendars: calendars, matcher: matcher)
        } else {
            meetings = []
        }
        lastFetch = Date()
        updateStatusTitle()
    }

    private func updateStatusTitle() {
        guard let button = statusItem.button else { return }
        let now = Date()
        let current = meetings.first { $0.start <= now && $0.end > now }
        let next = meetings.first { $0.start > now }

        var text = ""
        if let next, next.start.timeIntervalSince(now) <= soonWindow {
            text = "\(truncate(next.title)) · in \(Self.shortDuration(next.start.timeIntervalSince(now)))"
        } else if let current {
            text = "\(truncate(current.title)) · now"
        } else if let next, Calendar.current.isDateInToday(next.start) {
            text = Self.timeFormatter.string(from: next.start)
        }
        let title = text.isEmpty ? "" : " " + text

        // The ring fills over the "soon" window, one step per countdown minute.
        var progress: CGFloat?
        if let next, next.start.timeIntervalSince(now) <= soonWindow {
            let shownMinutes = (next.start.timeIntervalSince(now) / 60).rounded(.up)
            progress = CGFloat(1 - shownMinutes * 60 / soonWindow)
        }

        let alerting = meetings.contains { isAlerting($0, now: now) }
        defer { scheduleNextTick(alerting: alerting, now: now) }
        let beeping = meetings.contains { isAlerting($0, now: now) && $0.start.timeIntervalSince(now) <= beepWindow }
        if beeping, settingsStore.settings.beepWhileAlerting, now.timeIntervalSince(lastBeep) >= beepInterval - 0.1 {
            alertSound?.stop()
            alertSound?.play()
            lastBeep = now
        }
        // Alternate red/normal every half second until the menu is opened.
        let blinkOn = alerting && Int(now.timeIntervalSinceReferenceDate * 2) % 2 == 0
        let render = "\(title)|\(alerting)|\(blinkOn)|\(accessState)|\(progress.map { "\($0)" } ?? "-")"
        guard render != lastRender else { return }
        lastRender = render

        if alerting {
            button.attributedTitle = NSAttributedString(
                string: title,
                attributes: [.foregroundColor: blinkOn ? NSColor.systemRed : NSColor.labelColor,
                             .font: NSFont.menuBarFont(ofSize: 0)])
            button.image = blinkOn ? RingIcon.image(progress: nil, red: true) : RingIcon.image(progress: progress)
        } else {
            button.title = title
            button.image = accessState == .denied
                ? RingIcon.image(progress: nil, glyph: "exclamationmark")
                : RingIcon.image(progress: progress)
        }
    }

    private func isAlerting(_ meeting: Meeting, now: Date) -> Bool {
        meeting.start.timeIntervalSince(now) <= alertWindow
            && meeting.end > now
            && meeting.start > launchDate
            && !acknowledged.contains(meeting.id)
    }

    func menuWillOpen(_ menu: NSMenu) {
        let now = Date()
        for m in meetings where isAlerting(m, now: now) {
            acknowledged.insert(m.id)
        }
        alertSound?.stop()
        updateStatusTitle()
    }

    private func truncate(_ s: String, to max: Int = 22) -> String {
        s.count <= max ? s : String(s.prefix(max - 1)) + "…"
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()
        let now = Date()

        switch accessState {
        case .denied:
            menu.addItem(disabled("Calendar access is off"))
            menu.addItem(item("Open Privacy Settings…", #selector(openPrivacySettings)))
        case .unknown:
            menu.addItem(disabled("Waiting for calendar access…"))
        case .granted:
            if meetings.isEmpty {
                menu.addItem(disabled("No meetings today or tomorrow"))
                if !hasExchangeCalendar() {
                    menu.addItem(disabled("Tip: add your Microsoft 365 account in"))
                    menu.addItem(disabled("System Settings → Internet Accounts"))
                    menu.addItem(item("Open Internet Accounts…", #selector(openInternetAccounts)))
                }
            } else {
                let cal = Calendar.current
                var lastSection: String?
                var assignedShortcut = false
                for m in meetings {
                    let section = cal.isDateInToday(m.start) ? "Today" : (cal.isDateInTomorrow(m.start) ? "Tomorrow" : "Later")
                    if section != lastSection {
                        if lastSection != nil { menu.addItem(.separator()) }
                        menu.addItem(NSMenuItem.sectionHeader(title: section))
                        lastSection = section
                    }
                    let inProgress = m.start <= now
                    let when = inProgress
                        ? "Now (until \(Self.timeFormatter.string(from: m.end)))"
                        : Self.timeFormatter.string(from: m.start)
                    let mi = NSMenuItem(title: "\(when)   \(m.title)", action: nil, keyEquivalent: "")
                    mi.target = self
                    // Unique pattern names, in the order their links were found.
                    var names: [String] = []
                    for link in m.links where !names.contains(link.name) { names.append(link.name) }
                    let attributed = NSMutableAttributedString(
                        string: when + "   ",
                        attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 0, weight: inProgress ? .semibold : .regular)])
                    attributed.append(NSAttributedString(string: m.title, attributes: [.font: NSFont.menuFont(ofSize: 0)]))
                    attributed.append(NSAttributedString(
                        string: names.isEmpty ? "" : "  " + names.joined(separator: ", "),
                        attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
                    mi.attributedTitle = attributed
                    mi.image = Self.dot(color: m.calendarColor ?? .systemBlue)
                    switch m.links.count {
                    case 0:
                        mi.action = #selector(openCalendarApp)
                        mi.toolTip = "No links found; opens the Calendar app"
                    case 1:
                        mi.action = #selector(openLink(_:))
                        mi.representedObject = m.links[0].url
                        mi.toolTip = m.links[0].url.absoluteString
                    default:
                        let links = NSMenu()
                        for link in m.links { links.addItem(linkItem(link)) }
                        mi.submenu = links
                    }
                    // ⌘J opens the first link of the first meeting that has one.
                    if !assignedShortcut, !m.links.isEmpty {
                        (mi.submenu?.items.first ?? mi).keyEquivalent = "j"
                        assignedShortcut = true
                    }
                    menu.addItem(mi)
                }
            }
        }

        menu.addItem(.separator())
        if accessState == .granted {
            menu.addItem(calendarsMenuItem())
        }
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(item("Quit MeetBar", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
    }

    private func linkItem(_ link: MeetingLink) -> NSMenuItem {
        let li = NSMenuItem(title: link.displayName, action: #selector(openLink(_:)), keyEquivalent: "")
        li.target = self
        li.representedObject = link.url
        li.toolTip = link.url.absoluteString
        let title = NSMutableAttributedString(string: link.displayName, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        // With link text, the pattern name moves into the grey detail.
        let detail = (link.text == nil ? "" : link.name + " · ") + Self.shortLink(link.url)
        title.append(NSAttributedString(
            string: "  " + detail,
            attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        li.attributedTitle = title
        return li
    }

    /// Host and path, shortened, so several links of the same kind can be told apart.
    private static func shortLink(_ url: URL) -> String {
        let full = (url.host ?? "") + url.path
        return full.count <= 48 ? full : String(full.prefix(47)) + "…"
    }

    /// One section per account: a link to that account's calendar on the web (when
    /// it has one), then its calendars, ticked when MeetBar searches them.
    private func calendarsMenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        submenu.addItem(item("Open Calendar App", #selector(openCalendarApp)))

        let excluded = Set(settingsStore.settings.excludedCalendarIDs)
        let bySource = Dictionary(grouping: store.calendars(for: .event)) { $0.source.sourceIdentifier }
        let sources = bySource.values.compactMap { $0.first?.source }
            .sorted { (Self.rank($0), $0.title) < (Self.rank($1), $1.title) }
        for source in sources {
            submenu.addItem(.separator())
            submenu.addItem(NSMenuItem.sectionHeader(title: Self.accountName(source)))
            if let web = Self.webCalendar(for: source) {
                let open = item("Open \(web.name)", #selector(openURLItem(_:)))
                open.representedObject = web.url
                submenu.addItem(open)
            }
            let calendars = (bySource[source.sourceIdentifier] ?? [])
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            for calendar in calendars {
                let id = calendar.calendarIdentifier
                submenu.addItem(CheckMenuItemView.item(
                    title: calendar.title, color: calendar.color, isOn: !excluded.contains(id)
                ) { [weak self] _ in
                    self?.settingsStore.toggleCalendar(id)
                })
            }
        }
        submenu.addItem(.separator())
        submenu.addItem(disabled("Ticked calendars are searched for meetings"))
        submenu.addItem(disabled("⌥-click to change several at once"))

        let calendarsItem = NSMenuItem(title: "Calendars", action: nil, keyEquivalent: "")
        calendarsItem.submenu = submenu
        return calendarsItem
    }

    private static func rank(_ source: EKSource) -> Int {
        switch source.sourceType {
        case .exchange: return 0
        case .calDAV: return 1
        case .local: return 2
        case .mobileMe: return 3
        case .subscribed: return 4
        case .birthdays: return 5
        @unknown default: return 6
        }
    }

    private static func accountName(_ source: EKSource) -> String {
        if source.sourceType == .exchange && source.title == "Exchange" { return "Microsoft 365" }
        return source.title
    }

    private static func webCalendar(for source: EKSource) -> (name: String, url: URL)? {
        let title = source.title.lowercased()
        switch source.sourceType {
        case .exchange:
            return ("Outlook on the Web", URL(string: "https://outlook.office.com/calendar/view/day")!)
        case .calDAV where title.contains("icloud"):
            return ("iCloud Calendar", URL(string: "https://www.icloud.com/calendar/")!)
        case .calDAV where title.contains("google") || title.contains("gmail"):
            return ("Google Calendar", URL(string: "https://calendar.google.com/")!)
        default:
            return nil
        }
    }

    private func hasExchangeCalendar() -> Bool {
        store.calendars(for: .event).contains { $0.source.sourceType == .exchange }
    }

    private func item(_ title: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        mi.target = target ?? self
        return mi
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    // MARK: - Actions

    @objc private func openLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(LinkOpener.url(for: url, zoomInApp: settingsStore.settings.openZoomInApp))
    }

    @objc private func openSettings() {
        settingsWindow.show()
    }

    /// Menu bar apps have no visible main menu, but text fields only get
    /// Cut/Copy/Paste/Undo shortcuts when an Edit menu exists.
    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appItem.submenu?.addItem(withTitle: "Quit MeetBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    @objc private func openURLItem(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openCalendarApp() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
    }

    @objc private func openInternetAccounts() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")!)
    }

    // MARK: - Formatting

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    static func shortDuration(_ interval: TimeInterval) -> String {
        let minutes = max(1, Int((interval / 60).rounded(.up)))
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    private static func dot(color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
    }
}
