import Foundation
import SwiftUI
import EventKit
import os

public enum CalendarSidebarLoadState: Equatable { case idle, loading, loaded, failed(String) }

public enum CalendarViewMode: String, CaseIterable, Identifiable {
    case day, week, month
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .day: return "Day"
        case .week: return "Week"
        case .month: return "Month"
        }
    }
    /// ⌘1 / ⌘2 / ⌘3
    public var shortcut: Character {
        switch self {
        case .day: return "1"
        case .week: return "2"
        case .month: return "3"
        }
    }
}

/// What the main window's detail area shows.
public enum MainSection: String { case upcoming, calendar, todo }

@MainActor
public final class CalendarStore: ObservableObject {
    /// Upcoming dashboard (default) or the calendar views; remembered across launches.
    @Published public var section: MainSection = MainSection(rawValue: UserDefaults.standard.string(forKey: "mainSection") ?? "") ?? .upcoming {
        didSet { if oldValue != section { UserDefaults.standard.set(section.rawValue, forKey: "mainSection") } }
    }
    @Published public private(set) var calendars: [GCalendar] = []
    @Published public private(set) var events: [CalendarEvent] = []
    @Published public private(set) var loadState: CalendarSidebarLoadState = .idle
    @Published public var hiddenCalendarKeys: Set<String>
    /// Calendars marked as work (#52); "Work only" shows just these.
    @Published public private(set) var workCalendarKeys: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "workCalendars") ?? [])
    /// Show only work calendars everywhere (menu bar, Upcoming, calendar views, alerts and auto-join).
    @Published public var workOnly: Bool = UserDefaults.standard.bool(forKey: "workOnly") {
        didSet { if oldValue != workOnly { UserDefaults.standard.set(workOnly, forKey: "workOnly") } }
    }
    @Published public var anchor = Date()
    @Published public var selectedDay = Calendar.app.startOfDay(for: Date())
    @Published public var actionError: String?
    /// The event sheet open in the main window (quick add or the full form).
    @Published var composer: EventComposer?
    /// When the last load finished without an error.
    @Published public private(set) var lastSynced: Date?
    @Published public private(set) var isRefreshing = false
    /// Google accounts whose sign-in has expired (Settings › Accounts or the sidebar can reconnect them).
    @Published public private(set) var expiredAccounts: [String] = []
    @Published public var viewMode: CalendarViewMode = .month {
        didSet {
            guard oldValue != viewMode else { return }
            UserDefaults.standard.set(viewMode.rawValue, forKey: "calendarViewMode")
            anchor = selectedDay
            refresh()
        }
    }
    /// Month shown by the menu bar's mini calendar; included in the fetch range so its event dots are populated.
    @Published public var menuAnchor = Date()
    @Published public private(set) var appleEnabled: Bool = UserDefaults.standard.bool(forKey: "appleCalendarEnabled")
    @Published public private(set) var appleAccessDenied = false
    /// Set once this launch has asked macOS for Calendar access from `load()`, so a dismissed prompt doesn't come back on
    /// every refresh.
    private var appleAccessAsked = false
    /// Meeting-first rules (Settings › Events).
    @Published public var filters = EventFilterSettings.load() {
        didSet { if oldValue != filters { filters.save() } }
    }

    /// Called on the main actor with the upcoming meetings that changed or were cancelled since the previous sync (#30).
    var onMeetingChanges: (@MainActor ([MeetingChange]) -> Void)?
    /// The previous sync, compared with each new one to spot changes. Starts from the copy saved by the last run, so
    /// changes made while Meetball was closed or restarting are reported too.
    private var snapshot: EventSnapshot? = StoredEventSnapshot.load()?.snapshot(now: Date())
    /// `log show --last 2h --predicate 'subsystem == "app.meetball"'` shows what each sync compared and found.
    private let changeLog = Logger(subsystem: "app.meetball", category: "changes")
    /// Events deleted in Meetball, so their disappearance isn't reported as a cancellation.
    private var locallyRemoved = Set<String>()

    let session: SessionManager
    private var client: GoogleCalendarClient
    /// Google calendars' sync tokens and events, so a refresh asks Google only for what changed.
    private let googleSync = GoogleSyncCache()
    private let apple = AppleCalendarClient()
    private var storeObserver: NSObjectProtocol?
    private var timer: Timer?
    private var refreshTask: Task<Void, Never>?
    /// Bumped by every load; only the newest one may publish its results.
    private var loadGeneration = 0
    /// Coalesces bursts of `EKEventStoreChanged` (a Calendar.app sync posts several) into one reload.
    private var storeChangeTask: Task<Void, Never>?
    @AppStorage("refreshIntervalSeconds") var refreshInterval: Double = 120

    init(session: SessionManager) {
        self.session = session
        self.client = GoogleCalendarClient(session: session)
        hiddenCalendarKeys = Set(UserDefaults.standard.stringArray(forKey: "hiddenCalendars") ?? [])
        viewMode = CalendarViewMode(rawValue: UserDefaults.standard.string(forKey: "calendarViewMode") ?? "") ?? .month
        storeObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.appleStoreChanged() }
        }
    }

    var hasAnySource: Bool { !session.accounts.isEmpty || appleEnabled }

    /// Ask macOS for Calendar access and, if granted, start reading calendars configured in Calendar.app.
    func enableApple() async {
        let ok = await apple.requestAccess()
        appleAccessDenied = !ok
        appleEnabled = ok
        UserDefaults.standard.set(ok, forKey: "appleCalendarEnabled")
        refresh()
    }

    func disableApple() {
        appleEnabled = false
        UserDefaults.standard.set(false, forKey: "appleCalendarEnabled")
        refresh()
    }

    /// Range the main window shows: full weeks of the month, or the week containing the selected day.
    var visibleRange: DateInterval {
        switch viewMode {
        case .month: return CalendarVisibleRangeBuilder.build(anchor: anchor)
        case .week, .day: return Calendar.app.dateInterval(of: .weekOfYear, for: selectedDay)!
        }
    }

    /// Days shown as columns in the day/week time grid.
    var displayedDays: [Date] {
        switch viewMode {
        case .day: return [selectedDay]
        case .week, .month:
            let start = Calendar.app.dateInterval(of: .weekOfYear, for: selectedDay)!.start
            return (0..<7).compactMap { Calendar.app.date(byAdding: .day, value: $0, to: start) }
        }
    }

    /// "Work only" is in effect: it's on and at least one calendar is marked as work.
    var isWorkOnly: Bool { workOnly && !workCalendarKeys.isEmpty }
    /// A calendar is shown when it isn't hidden and, with "Work only" on, it's a work calendar.
    func isShown(_ calendarKey: String) -> Bool {
        CalendarVisibility.isShown(calendarKey, hidden: hiddenCalendarKeys, work: workCalendarKeys, workOnly: workOnly)
    }
    /// Loaded events on calendars that are currently visible.
    var visibleEvents: [CalendarEvent] { events.filter { isShown($0.calendarKey) } }
    var visibleCalendars: [GCalendar] { calendars.filter { isShown($0.key) } }
    /// Visible events split by the meeting-first rules.
    var meetingFeed: EventFilterResult { EventFilter.apply(visibleEvents, settings: filters) }
    /// Events the menu bar title, join shortcut and Meeting Guardian act on.
    var meetingEvents: [CalendarEvent] { meetingFeed.shown }
    /// Sources (Google accounts, Apple Calendar accounts) that have calendars, in sidebar order.
    var sources: [String] {
        var seen: [String] = []
        for c in calendars where !seen.contains(c.accountEmail) { seen.append(c.accountEmail) }
        return seen
    }
    /// What the Day, Week and Month views lay out: visible events, less those the filters hide when Settings fades
    /// them all the way out.
    var calendarEvents: [CalendarEvent] { EventFilter.calendarEvents(visibleEvents, settings: filters) }
    var derived: CalendarDerivedEvents { CalendarDerivedEventsBuilder.build(events: calendarEvents, range: visibleRange) }

    func startAutoRefresh() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: max(30, refreshInterval), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(.timer) }
        }
        refresh(.timer)
    }

    /// Why a reload was asked for. The timer and the user also ask Calendar.app's accounts to sync with their servers.
    enum RefreshReason { case local, timer, user }

    /// Reloads events. Pass `.user` from Refresh buttons and ⌘R: that also asks Apple Calendar's servers for changes
    /// and reopens the EventKit store, so the view can't stay on stale data.
    func refresh(_ reason: RefreshReason = .local) {
        if appleEnabled, reason != .local { apple.sync(fresh: reason == .user) }
        refreshTask?.cancel()
        let full = reason == .user
        refreshTask = Task {
            // Refresh and ⌘R reload every Google calendar in full, not just what changed.
            if full { await googleSync.forgetAll() }
            await load()
        }
    }

    private func appleStoreChanged() {
        guard appleEnabled else { return }
        storeChangeTask?.cancel()
        storeChangeTask = Task {
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            refresh()
        }
    }

    func load() async {
        guard hasAnySource else { calendars = []; events = []; loadState = .idle; return }
        loadGeneration += 1
        let generation = loadGeneration
        if calendars.isEmpty { loadState = .loading }
        isRefreshing = true
        // A superseded load must not clear the spinner of the one that replaced it.
        defer { if generation == loadGeneration { isRefreshing = false } }
        var expired: [String] = []
        var cals: [GCalendar] = []; var evs: [CalendarEvent] = []; var firstError: String?
        var loadedKeys = Set<String>(), attemptedKeys = Set<String>()
        // fetch a wider window so the menu bar / guardian always has upcoming events
        let r = visibleRange, m = CalendarVisibleRangeBuilder.build(anchor: menuAnchor)
        let range = DateInterval(start: min(r.start, m.start, Date().addingTimeInterval(-86400)),
                                 end: max(r.end, m.end, Date().addingTimeInterval(7 * 86400)))
        for acct in session.accounts {
            do {
                let c = try await client.calendars(email: acct.email)
                cals += c
                attemptedKeys.formUnion(c.map(\.key))
                for cal in c where !hiddenCalendarKeys.contains(cal.key) {
                    if Task.isCancelled { return }
                    evs += try await client.events(for: cal, range: range, cache: googleSync)
                    loadedKeys.insert(cal.key)
                }
            } catch {
                if case MeetySessionError.noAccount = error {
                    session.invalidate(email: acct.email)
                    expired.append(acct.email)
                }
                firstError = error.localizedDescription
            }
        }
        if appleEnabled, !apple.isAuthorized, apple.isUndetermined, !appleAccessAsked {
            // Apple Calendar was turned on, but macOS has no answer for this copy of the app (a TestFlight build that
            // replaced a locally built one keeps the setting, not the access). Ask once per launch instead of showing
            // an empty calendar.
            appleAccessAsked = true
            _ = await apple.requestAccess()
        }
        if appleEnabled {
            if apple.isAuthorized {
                appleAccessDenied = false
                let c = apple.calendars()
                cals += c
                attemptedKeys.formUnion(c.map(\.key))
                for cal in c where !hiddenCalendarKeys.contains(cal.key) {
                    evs += apple.events(for: cal, range: range)
                    loadedKeys.insert(cal.key)
                }
            } else {
                appleAccessDenied = true
                firstError = firstError ?? "Calendar access is off. Enable Meetball in System Settings › Privacy & Security › Calendars (if it already shows on, switch it off and on again)."
            }
        }
        // A newer load replaced this one (a cancelled request surfaces as an error above): drop these partial results
        // instead of publishing them, and leave change detection to the newer load.
        guard !Task.isCancelled, generation == loadGeneration else { return }
        calendars = cals
        events = RecurrenceClassifier.annotate(evs).sorted { $0.start < $1.start }
        loadState = firstError.map { .failed($0) } ?? .loaded
        expiredAccounts = expired
        if firstError == nil { lastSynced = Date() }
        noteChanges(EventSnapshot(events: evs, calendars: loadedKeys, range: range), attempted: attemptedKeys)
    }

    /// Compares this sync with the previous one and reports upcoming meetings that moved or disappeared.
    private func noteChanges(_ current: EventSnapshot, attempted: Set<String>) {
        let now = Date()
        // Accounts that failed this time keep their previous events, so they're compared again next sync.
        let next = current.carryingOver(snapshot, hidden: hiddenCalendarKeys, attempted: attempted)
        defer {
            snapshot = next
            StoredEventSnapshot(next, savedAt: now).save()
        }
        guard let previous = snapshot else {
            changeLog.notice("First sync: \(current.events.count) events, nothing to compare yet")
            return
        }
        let found = MeetingChangeDetector.diff(old: previous, new: current, now: now, ignoring: locallyRemoved)
        let changes = found
            .filter { isShown($0.event.calendarKey) && EventFilter.hideReason($0.event, settings: filters) == nil }
        changeLog.notice("Compared \(previous.events.count) → \(current.events.count) events on \(previous.calendars.intersection(current.calendars).count) shared calendars: \(found.count) changes, \(changes.count) after filters")
        for c in found {
            changeLog.notice("\(MeetingChangeText.title(c), privacy: .private) at \(c.event.start) on \(c.event.calendarKey, privacy: .private)")
        }
        // A local delete is forgotten once a sync has confirmed it.
        locallyRemoved.subtract(locallyRemoved.filter { previous.events[$0] != nil && current.events[$0] == nil })
        if !changes.isEmpty { onMeetingChanges?(changes) }
    }

    func toggle(_ cal: GCalendar) {
        if hiddenCalendarKeys.contains(cal.key) { hiddenCalendarKeys.remove(cal.key) } else { hiddenCalendarKeys.insert(cal.key) }
        UserDefaults.standard.set(Array(hiddenCalendarKeys), forKey: "hiddenCalendars")
        refresh()
    }

    func isWork(_ cal: GCalendar) -> Bool { workCalendarKeys.contains(cal.key) }

    /// Marks or unmarks a calendar as work (#52). Unmarking the last one leaves "Work only" with nothing to show, so it turns off.
    func toggleWork(_ cal: GCalendar) {
        if workCalendarKeys.contains(cal.key) { workCalendarKeys.remove(cal.key) } else { workCalendarKeys.insert(cal.key) }
        UserDefaults.standard.set(Array(workCalendarKeys), forKey: "workCalendars")
        if workCalendarKeys.isEmpty { workOnly = false }
    }

    /// Switches between work calendars only and everything (⌘⇧O, the sidebar, the menu bar's Work key).
    func toggleWorkOnly() {
        guard !workCalendarKeys.isEmpty else { return }
        workOnly.toggle()
        Toast.show(workOnly ? "Showing work calendars only" : "Showing all calendars", systemImage: "briefcase")
    }

    func create(_ draft: NewEventDraft) async -> Bool {
        do {
            try await client.create(draft); refresh()
            Toast.show(draft.isFocusBlock ? "Focus block added" : "Added \u{201C}\(draft.title.isEmpty ? "event" : draft.title)\u{201D}",
                       systemImage: "calendar.badge.plus")
            return true
        }
        catch { actionError = draft.isFocusBlock ? "Could not add focus block: \(error.localizedDescription)" : "Could not create event: \(error.localizedDescription)"; return false }
    }

    func delete(_ e: CalendarEvent) async {
        if AppleCalendarClient.isApple(e.accountEmail) { actionError = "Apple Calendar events are read-only in Meetball."; return }
        do {
            try await client.delete(e); events.removeAll { $0.uid == e.uid }
            locallyRemoved.insert(e.uid)
            Toast.show("Deleted \u{201C}\(e.title)\u{201D}", systemImage: "trash")
        }
        catch { actionError = "Could not delete event: \(error.localizedDescription)" }
    }

    /// Going / Maybe / Not going on a Google event. The change shows straight away and is undone if Google refuses it.
    /// EventKit can't change a reply, so Apple Calendar events are answered in Calendar.
    func respond(_ e: CalendarEvent, _ response: AttendeeResponse) async {
        if AppleCalendarClient.isApple(e.accountEmail) { actionError = "Reply to Apple Calendar events in Calendar."; return }
        guard e.canRespond, e.selfResponse != response else { return }
        let before = events
        events = events.map { $0.uid == e.uid ? $0.responding(response) : $0 }
        do {
            try await client.respond(e, response)
            Toast.show(response.replyToast, systemImage: response.symbol)
            refresh()
        } catch {
            events = before
            actionError = "Could not update your reply: \(error.localizedDescription)"
        }
    }

    func shiftMonth(_ n: Int) {
        anchor = Calendar.app.date(byAdding: .month, value: n, to: anchor) ?? anchor
        refresh()
    }

    /// Previous/next period for the current view mode (← / →).
    func step(_ n: Int) {
        switch viewMode {
        case .month: shiftMonth(n)
        case .week: select(Calendar.app.date(byAdding: .day, value: 7 * n, to: selectedDay) ?? selectedDay)
        case .day: moveSelectedDay(n)
        }
    }

    /// Moves the selected day (J / K); the visible month/week follows.
    func moveSelectedDay(_ n: Int) {
        select(Calendar.app.date(byAdding: .day, value: n, to: selectedDay) ?? selectedDay)
    }

    /// The calendar on `day`, in the Day view (a to-do's meeting).
    func showDay(_ day: Date) {
        section = .calendar
        viewMode = .day
        select(day)
    }

    func goToday() {
        select(Date())
        refresh()
    }

    /// Selects a day and refetches only when the visible range changed.
    func select(_ day: Date) {
        let before = visibleRange
        selectedDay = Calendar.app.startOfDay(for: day)
        anchor = selectedDay
        if visibleRange != before { refresh() }
    }

    func setMenuAnchor(_ month: Date) {
        let cal = Calendar.app
        guard !cal.isDate(month, equalTo: menuAnchor, toGranularity: .month) else { return }
        menuAnchor = month
        refresh()
    }

    /// Upcoming, non-all-day events that haven't ended, across visible calendars.
    func upcoming(limit: Int = 8, now: Date = Date()) -> [CalendarEvent] {
        Array(meetingEvents.filter { !$0.isAllDay && !$0.isDeclined && $0.end > now }.prefix(limit))
    }
}

