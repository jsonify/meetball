import Foundation

/// How strongly Meeting Guardian interrupts for a calendar or a rule.
public enum AlertIntensity: String, Codable, CaseIterable, Identifiable {
    case off, soft, headsUp, hard
    public var id: String { rawValue }
    public var style: AlertStyle? {
        switch self {
        case .off: return nil
        case .soft: return .soft
        case .headsUp: return .headsUp
        case .hard: return .hard
        }
    }
    public init(_ style: AlertStyle?) {
        switch style {
        case nil: self = .off
        case .soft: self = .soft
        case .headsUp: self = .headsUp
        case .hard: self = .hard
        }
    }
    public var title: String { style?.shortTitle ?? "Off" }
}

/// What makes a meeting important.
public enum ImportanceKind: String, Codable, CaseIterable, Identifiable {
    case externalAttendees, organizerIsMe, titleContains, recurringDaily
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .externalAttendees: return "Has external attendees"
        case .organizerIsMe: return "I'm the organiser"
        case .titleContains: return "Title contains"
        case .recurringDaily: return "Repeats daily"
        }
    }
    /// Intensity a new rule of this kind starts with.
    public var suggested: AlertIntensity {
        switch self {
        case .externalAttendees: return .hard
        case .organizerIsMe: return .headsUp
        case .titleContains: return .hard
        case .recurringDaily: return .soft
        }
    }
}

public struct ImportanceRule: Codable, Hashable, Identifiable {
    public var id = UUID()
    public var kind: ImportanceKind
    /// Comma-separated words for `.titleContains`.
    public var text = ""
    public var intensity: AlertIntensity
    public var enabled = true

    public init(kind: ImportanceKind, text: String = "", intensity: AlertIntensity? = nil, enabled: Bool = true) {
        self.kind = kind; self.text = text; self.intensity = intensity ?? kind.suggested; self.enabled = enabled
    }

    public func matches(_ e: CalendarEvent) -> Bool {
        switch kind {
        case .externalAttendees: return e.hasExternalAttendees
        case .organizerIsMe: return e.organizerIsSelf
        case .titleContains: return EventFilter.matchesKeyword(e.title, text.split(separator: ",").map(String.init))
        case .recurringDaily: return e.recurrence == .daily
        }
    }

    /// "Has external attendees → Hard"
    public var summary: String {
        let cond = kind == .titleContains ? "Title contains \u{201C}\(text)\u{201D}" : kind.title
        return "\(cond) → \(intensity.title)"
    }
}

extension CalendarEvent {
    /// Someone invited whose email domain differs from yours (rooms and resources don't count).
    public var hasExternalAttendees: Bool {
        let selfEmail = participants.first(where: \.isSelf)?.email ?? (accountEmail.contains("@") ? accountEmail : nil)
        guard let mine = selfEmail.flatMap(Self.domain) else { return false }
        return participants.contains { p in
            guard !p.isSelf, !p.isResource, let d = p.email.flatMap(Self.domain) else { return false }
            return d != mine && !d.hasSuffix("calendar.google.com")
        }
    }

    static func domain(_ email: String) -> String? {
        guard let at = email.lastIndex(of: "@") else { return nil }
        let d = email[email.index(after: at)...].lowercased()
        return d.isEmpty ? nil : d
    }
}

// MARK: - Whose event is it

/// Tells your meetings from other people's events that land on your calendars (a coworker's calendar you can see, an
/// event shared with you that you aren't invited to).
public enum MeetingOwnership {
    /// Your addresses: the ones typed in Settings, the Google accounts signed in, accounts named by an address (a Google
    /// account added to macOS shows up in Apple Calendar as "Apple · you@company.com"), and guest entries the source
    /// marks as you.
    public static func myEmails(typed: [String], events: [CalendarEvent]) -> Set<String> {
        var found = Set(typed.map(normalized).filter(EmailValidator.isValid))
        for e in events {
            let account = e.accountEmail.hasPrefix(applePrefix) ? String(e.accountEmail.dropFirst(applePrefix.count)) : e.accountEmail
            if EmailValidator.isValid(account) { found.insert(normalized(account)) }
            for p in e.participants where p.isSelf {
                if let m = p.email, EmailValidator.isValid(m) { found.insert(normalized(m)) }
            }
        }
        return found
    }

    /// Someone else's event, not a meeting of yours: people are listed on it, you aren't among them, and you don't
    /// organise it. Only judged where Meetball knows your address at the same place (one of `myEmails` shares a domain
    /// with someone listed); otherwise it can't tell, and the event counts as yours.
    public static func isSomeoneElses(_ e: CalendarEvent, myEmails: Set<String>) -> Bool {
        if e.organizerIsSelf || e.participants.contains(where: \.isSelf) { return false }
        let listed = Set((e.participants.filter { !$0.isResource }.compactMap(\.email) + e.attendees + [e.organizerEmail].compactMap { $0 })
            .map(normalized).filter { !$0.isEmpty && !$0.hasSuffix("resource.calendar.google.com") })
        guard !listed.isEmpty, listed.isDisjoint(with: myEmails) else { return false }
        let myDomains = Set(myEmails.compactMap(CalendarEvent.domain))
        return listed.contains { CalendarEvent.domain($0).map(myDomains.contains) ?? false }
    }

    /// `AppleCalendarClient.sourcePrefix` (which is main-actor isolated).
    static let applePrefix = "Apple · "

    static func normalized(_ email: String) -> String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}

/// Decides the alert style for an event. Order:
/// 1. A calendar set to Off never alerts (on any plan), unless the event was switched back on by itself.
/// 1b. Someone else's event (you aren't invited) alerts at `notInvited` (Off by default), unless turned on by itself.
/// 2. Free plan: soft reminders only.
/// 3. The first enabled importance rule that matches.
/// 4. The calendar's intensity, else the default style.
public struct AlertPolicy {
    public var defaultStyle: AlertStyle
    public var calendarRules: [CalendarRule]
    public var importanceRules: [ImportanceRule]
    public var isPro: Bool
    /// uids of events on a calendar set to Off that alert anyway.
    public var alertOnEvents: Set<String> = []
    /// How strongly other people's events alert (`MeetingOwnership.isSomeoneElses`); nil leaves them to the other rules.
    public var notInvited: AlertIntensity? = nil
    /// Your addresses, for telling whose an event is.
    public var myEmails: Set<String> = []

    /// The event isn't yours and has its own (quieter) intensity.
    public func isNotInvited(_ e: CalendarEvent) -> Bool {
        notInvited != nil && !alertOnEvents.contains(e.uid) && MeetingOwnership.isSomeoneElses(e, myEmails: myEmails)
    }

    public func matchingRule(for e: CalendarEvent) -> ImportanceRule? {
        importanceRules.first { $0.enabled && $0.matches(e) }
    }

    /// nil means no alert.
    public func style(for e: CalendarEvent) -> AlertStyle? {
        let cal = calendarRules.first { $0.calendarKey == e.calendarKey }
        if let cal, cal.style == nil {
            // Off calendar: silent unless this event was turned on, which then alerts as if the calendar were Default
            // (a rule that matches still sets how loud, but can't silence what was asked for by hand).
            guard alertOnEvents.contains(e.uid) else { return nil }
            guard isPro else { return .soft }
            return matchingRule(for: e)?.intensity.style ?? defaultStyle
        }
        if isNotInvited(e), let level = notInvited {
            guard let style = level.style else { return nil }
            return isPro ? style : .soft
        }
        guard isPro else { return .soft }
        if let rule = matchingRule(for: e) { return rule.intensity.style }
        return cal?.style ?? defaultStyle
    }

    /// Why `style(for:)` chose what it did, for the live summary.
    public func reason(for e: CalendarEvent) -> String? {
        if alertOnEvents.contains(e.uid), calendarRules.contains(where: { $0.calendarKey == e.calendarKey && $0.style == nil }) {
            return "turned on for this event"
        }
        if isNotInvited(e) { return "not your meeting" }
        guard isPro else { return nil }
        if let rule = matchingRule(for: e) { return rule.kind == .titleContains ? "title rule" : rule.kind.title.lowercased() }
        if calendarRules.contains(where: { $0.calendarKey == e.calendarKey }) { return "calendar setting" }
        return nil
    }
}
