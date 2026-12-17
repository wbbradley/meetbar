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
    /// The link's own text from the invite, when it could be recovered.
    var text: String?

    var displayName: String { text ?? name }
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
        var texts: [String] = []
        if let url = event.url { texts.append(url.absoluteString) }
        if let location = event.location { texts.append(location) }
        if let notes = event.notes { texts.append(notes) }
        for text in texts {
            let range = NSRange(text.startIndex..., in: text)
            for match in Self.urlRegex.matches(in: text, range: range) {
                guard let r = Range(match.range, in: text) else { continue }
                let raw = String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?*"))
                guard let url = URL(string: raw), let name = service(for: raw) else { continue }
                let linkText = Self.linkText(in: text, before: r.lowerBound)
                    // Text that just repeats the address adds nothing.
                    .flatMap { raw.lowercased().contains($0.lowercased()) ? nil : $0 }
                if let i = found.firstIndex(where: { Self.sameLink($0.url, url) }) {
                    // Repeated link: keep the first position, but prefer the copy that
                    // carries a query (e.g. a Zoom password) and take text if missing.
                    if found[i].url.query == nil, url.query != nil {
                        found[i] = MeetingLink(url: url, name: found[i].name, text: found[i].text)
                    }
                    if found[i].text == nil { found[i].text = linkText }
                } else {
                    found.append(MeetingLink(url: url, name: name, text: linkText))
                }
            }
        }
        return found
    }

    /// The same link, or the same link with a query added (Google Meet appends a
    /// tracking query; a Zoom location may omit the password). Links whose queries
    /// differ are different: SharePoint identifies documents by query.
    private static func sameLink(_ a: URL, _ b: URL) -> Bool {
        if a == b { return true }
        guard a.query == nil || b.query == nil,
              a.host?.lowercased() == b.host?.lowercased(),
              a.path == b.path, a.fragment == b.fragment else { return false }
        return true
    }

    /// Words that label a link without saying what it is.
    private static let genericLinkText: Set<String> = [
        "join", "location", "link", "url", "here", "click here", "where", "web", "meeting link",
    ]

    /// Recovers a link's text from plain-text notes, where calendars flatten links
    /// into one of three shapes: `text<url>` (an HTML link), `Label: url`, or a
    /// label on the line just above a URL that sits alone on its line.
    static func linkText(in text: String, before start: String.Index) -> String? {
        // Swift treats "\r\n" as one Character, so match any newline character.
        let lineStart = text[..<start].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        var sameLine = Substring(text[lineStart..<start])

        if sameLine.hasSuffix("<") {
            sameLine.removeLast()
            // Several links can share a line: "a<url1> | b<url2>".
            if let sep = sameLine.lastIndex(where: { $0 == ">" || $0 == "|" }) {
                sameLine = sameLine[sameLine.index(after: sep)...]
            }
            return cleanLinkText(sameLine)
        }

        let beforeOnLine = sameLine.trimmingCharacters(in: .whitespaces)
        if !beforeOnLine.isEmpty {
            return beforeOnLine.hasSuffix(":") ? cleanLinkText(beforeOnLine.dropLast()) : nil
        }

        // URL alone on its line: use the line directly above, if it reads like a label.
        guard lineStart > text.startIndex else { return nil }
        let previousEnd = text.index(before: lineStart)
        let previousStart = text[..<previousEnd].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let previous = text[previousStart..<previousEnd].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !previous.hasSuffix("."), !previous.contains("://") else { return nil }
        return cleanLinkText(previous.hasSuffix(":") ? previous.dropLast() : Substring(previous))
    }

    private static func cleanLinkText<S: StringProtocol>(_ raw: S) -> String? {
        let t = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":-–—|•*_[]()")))
        guard (2...40).contains(t.count),
              t.rangeOfCharacter(from: .letters) != nil,
              !t.contains("://"),
              !genericLinkText.contains(t.lowercased())
        else { return nil }
        return t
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
