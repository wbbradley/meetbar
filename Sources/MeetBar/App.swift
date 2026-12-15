import AppKit
import EventKit
import ServiceManagement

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
    private var statusItem: NSStatusItem!
    private var meetings: [Meeting] = []
    private var accessState: AccessState = .unknown
    private var tickTimer: Timer?
    /// What the status item currently shows, so unchanged ticks skip the redraw.
    private var lastRender: String?
    private var lastFetch = Date.distantPast
    /// Meetings whose pre-start alert was dismissed by opening the menu.
    private var acknowledged: Set<String> = []

    private enum AccessState { case unknown, granted, denied }

    /// Show the meeting name in the menu bar this long before it starts.
    private let soonWindow: TimeInterval = 15 * 60
    /// Blink the menu bar item this long before a meeting starts.
    private let alertWindow: TimeInterval = 2 * 60
    /// Backstop re-read of the calendar; changes normally arrive via EKEventStoreChanged.
    private let fetchInterval: TimeInterval = 5 * 60


    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = RingIcon.image(progress: nil)
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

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
        meetings = accessState == .granted ? MeetingFinder.upcoming(store: store) : []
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

        let alerting = next.map { isAlerting($0, now: now) } ?? false
        defer { scheduleNextTick(alerting: alerting, now: now) }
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
        let remaining = meeting.start.timeIntervalSince(now)
        return remaining > 0 && remaining <= alertWindow && !acknowledged.contains(meeting.id)
    }

    func menuWillOpen(_ menu: NSMenu) {
        let now = Date()
        for m in meetings where isAlerting(m, now: now) {
            acknowledged.insert(m.id)
        }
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
                menu.addItem(disabled("No video meetings today or tomorrow"))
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
                    let mi = NSMenuItem(title: "\(when)   \(m.title)", action: #selector(join(_:)), keyEquivalent: "")
                    mi.target = self
                    mi.representedObject = m.link
                    mi.toolTip = m.link.absoluteString
                    let attributed = NSMutableAttributedString(
                        string: when + "   ",
                        attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 0, weight: inProgress ? .semibold : .regular)])
                    attributed.append(NSAttributedString(string: m.title, attributes: [.font: NSFont.menuFont(ofSize: 0)]))
                    attributed.append(NSAttributedString(
                        string: "  " + m.service,
                        attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
                    mi.attributedTitle = attributed
                    mi.image = Self.dot(color: m.calendarColor ?? .systemBlue)
                    if !assignedShortcut {
                        mi.keyEquivalent = "j"
                        assignedShortcut = true
                    }
                    menu.addItem(mi)
                }
            }
        }

        menu.addItem(.separator())
        menu.addItem(item("Open Outlook Calendar", #selector(openOutlook)))
        let login = item("Launch at Login", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(item("Quit MeetBar", #selector(NSApplication.terminate(_:)), key: "q", target: NSApp))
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

    @objc private func join(_ sender: NSMenuItem) {
        guard let link = sender.representedObject as? URL,
              let meeting = meetings.first(where: { $0.link == link }) else { return }
        NSWorkspace.shared.open(LinkFinder.openURL(for: meeting))
    }

    @objc private func openOutlook() {
        NSWorkspace.shared.open(URL(string: "https://outlook.office.com/calendar/view/day")!)
    }

    @objc private func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
    }

    @objc private func openInternetAccounts() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension")!)
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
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
