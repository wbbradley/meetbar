import AppKit
import EventKit

struct Meeting {
    /// Unique per occurrence, so acknowledging one recurrence doesn't silence the next.
    let id: String
    let title: String
    let start: Date
    let end: Date
    /// Every link matching a Settings pattern, in the order found. May be empty.
    let links: [MeetingLink]
    let calendarColor: NSColor?
}

struct MeetingLink: Equatable {
    let url: URL
    /// The name of the pattern that matched.
    let name: String
}

/// Finds meeting links in events using the user's patterns from Settings.
struct LinkMatcher {
    private static let urlRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>"'\]\)]+"#, options: [.caseInsensitive])

    private let rules: [(name: String, regex: NSRegularExpression)]

    /// Disabled patterns and ones that don't compile are skipped.
    init(patterns: [LinkPattern]) {
        rules = patterns.filter(\.enabled).compactMap { p in
            (try? NSRegularExpression(pattern: p.pattern, options: [.caseInsensitive])).map { (p.name, $0) }
        }
    }

    /// Every link in the event that matches a pattern, without duplicates, from
    /// the URL field, then the location, then the notes.
    func links(in event: EKEvent) -> [MeetingLink] {
        var found: [MeetingLink] = []
        var seen = Set<String>()
        var texts: [String] = []
        if let url = event.url { texts.append(url.absoluteString) }
        if let location = event.location { texts.append(location) }
        if let notes = event.notes { texts.append(notes) }
        for text in texts {
            let range = NSRange(text.startIndex..., in: text)
            for match in Self.urlRegex.matches(in: text, range: range) {
                guard let r = Range(match.range, in: text) else { continue }
                let raw = String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?*"))
                guard let url = URL(string: raw), let name = service(for: raw),
                      seen.insert(url.absoluteString).inserted else { continue }
                found.append(MeetingLink(url: url, name: name))
            }
        }
        return found
    }

    /// The name of the first enabled pattern matching the whole link, if any.
    func service(for link: String) -> String? {
        let range = NSRange(link.startIndex..., in: link)
        return rules.first { $0.regex.firstMatch(in: link, range: range) != nil }?.name
    }
}

enum LinkOpener {
    /// Zoom join links can open straight in the Zoom app, skipping the browser.
    static func url(for url: URL, zoomInApp: Bool) -> URL {
        guard zoomInApp,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = comps.host?.lowercased(),
              host.hasSuffix("zoom.us") || host.hasSuffix("zoomgov.com"),
              NSWorkspace.shared.urlForApplication(toOpen: URL(string: "zoommtg://zoom.us")!) != nil
        else { return url }
        let parts = comps.path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "j" else { return url }
        var out = URLComponents()
        out.scheme = "zoommtg"
        out.host = host
        out.path = "/join"
        var items = [URLQueryItem(name: "action", value: "join"),
                     URLQueryItem(name: "confno", value: String(parts[1]))]
        if let pwd = comps.queryItems?.first(where: { $0.name == "pwd" })?.value {
            items.append(URLQueryItem(name: "pwd", value: pwd))
        }
        out.queryItems = items
        return out.url ?? url
    }
}

enum MeetingFinder {
    /// Timed events in `calendars` that haven't ended yet, from now through the end of tomorrow.
    static func upcoming(store: EKEventStore, calendars: [EKCalendar], matcher: LinkMatcher, now: Date = Date()) -> [Meeting] {
        // An empty list would mean "all calendars" to EventKit.
        guard !calendars.isEmpty else { return [] }
        let cal = Calendar.current
        let start = now.addingTimeInterval(-12 * 3600)
        let end = cal.date(byAdding: .day, value: 2, to: cal.startOfDay(for: now))!
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
        return store.events(matching: predicate)
            .filter { !$0.isAllDay && $0.endDate > now && $0.status != .canceled }
            // Multi-day spans (on-call shifts, trips) aren't meetings.
            .filter { $0.endDate.timeIntervalSince($0.startDate) < 24 * 3600 }
            .filter { !isDeclined($0) }
            .filter { !($0.title ?? "").lowercased().hasPrefix("canceled:") }
            .map { event in
                Meeting(id: "\(event.calendarItemIdentifier)|\(event.startDate.timeIntervalSince1970)",
                        title: event.title ?? "(No title)", start: event.startDate, end: event.endDate,
                        links: matcher.links(in: event), calendarColor: event.calendar?.color)
            }
            .sorted { $0.start < $1.start }
    }

    private static func isDeclined(_ event: EKEvent) -> Bool {
        guard let me = event.attendees?.first(where: { $0.isCurrentUser }) else { return false }
        return me.participantStatus == .declined
    }
}
