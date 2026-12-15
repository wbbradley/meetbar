import AppKit
import EventKit

struct Meeting {
    /// Unique per occurrence, so acknowledging one recurrence doesn't silence the next.
    let id: String
    let title: String
    let start: Date
    let end: Date
    let link: URL
    let service: String
    let calendarColor: NSColor?
}

enum LinkFinder {
    private static let urlRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>"'\]\)]+"#, options: [.caseInsensitive])

    /// Returns the first video-meeting link found in the event, checking the
    /// URL field, then the location, then the notes.
    static func find(in event: EKEvent) -> (URL, String)? {
        var texts: [String] = []
        if let url = event.url { texts.append(url.absoluteString) }
        if let location = event.location { texts.append(location) }
        if let notes = event.notes { texts.append(notes) }
        for text in texts {
            let range = NSRange(text.startIndex..., in: text)
            for match in urlRegex.matches(in: text, range: range) {
                guard let r = Range(match.range, in: text) else { continue }
                let raw = String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?*"))
                guard let url = URL(string: raw), let service = service(for: url) else { continue }
                return (url, service)
            }
        }
        return nil
    }

    static func service(for url: URL) -> String? {
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        if host.hasSuffix("teams.microsoft.com") && (path.contains("meetup-join") || path.hasPrefix("/meet")) { return "Teams" }
        if host.hasSuffix("teams.live.com") && path.hasPrefix("/meet") { return "Teams" }
        if (host.hasSuffix("zoom.us") || host.hasSuffix("zoomgov.com"))
            && (path.hasPrefix("/j/") || path.hasPrefix("/my/") || path.hasPrefix("/w/") || path.hasPrefix("/s/")) { return "Zoom" }
        if host == "meet.google.com" && path.count > 1 { return "Meet" }
        if host.hasSuffix("webex.com") && (path.contains("/meet") || path.contains("/j.php") || path.contains("/join")) { return "Webex" }
        if host.hasSuffix("chime.aws") { return "Chime" }
        if host.hasSuffix("whereby.com") && path.count > 1 { return "Whereby" }
        if host == "facetime.apple.com" && path.hasPrefix("/join") { return "FaceTime" }
        return nil
    }

    /// Prefer opening Zoom links directly in the Zoom app when it's installed.
    static func openURL(for meeting: Meeting) -> URL {
        let url = meeting.link
        guard meeting.service == "Zoom",
              NSWorkspace.shared.urlForApplication(toOpen: URL(string: "zoommtg://zoom.us")!) != nil,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = comps.host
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
    /// Video meetings that haven't ended yet, from now through the end of tomorrow.
    static func upcoming(store: EKEventStore, now: Date = Date()) -> [Meeting] {
        let cal = Calendar.current
        let start = now.addingTimeInterval(-12 * 3600)
        let end = cal.date(byAdding: .day, value: 2, to: cal.startOfDay(for: now))!
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate)
            .filter { !$0.isAllDay && $0.endDate > now && $0.status != .canceled }
            .filter { !isDeclined($0) }
            .filter { !($0.title ?? "").lowercased().hasPrefix("canceled:") }
            .compactMap { event -> Meeting? in
                guard let (link, service) = LinkFinder.find(in: event) else { return nil }
                return Meeting(id: "\(event.calendarItemIdentifier)|\(event.startDate.timeIntervalSince1970)",
                               title: event.title ?? "(No title)", start: event.startDate, end: event.endDate,
                               link: link, service: service, calendarColor: event.calendar?.color)
            }
            .sorted { $0.start < $1.start }
    }

    private static func isDeclined(_ event: EKEvent) -> Bool {
        guard let me = event.attendees?.first(where: { $0.isCurrentUser }) else { return false }
        return me.participantStatus == .declined
    }
}
