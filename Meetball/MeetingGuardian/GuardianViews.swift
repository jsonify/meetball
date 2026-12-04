import SwiftUI
import SK1Tokens
import SK1UI

/// Countdown text used by the alert overlays.
public enum AlertCountdown {
    /// "4:59" or "1:02:03" before the start; "Now" in the first minute after it; then "3 min ago".
    public static func clock(until start: Date, now: Date) -> String {
        let t = start.timeIntervalSince(now)
        if t > 0 {
            let s = Int(t.rounded(.up)), h = s / 3600, m = (s % 3600) / 60, sec = s % 60
            return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
        }
        let ago = Int(-t / 60)
        return ago < 1 ? "Now" : "\(ago) min ago"
    }

    /// Label above the clock.
    public static func caption(until start: Date, now: Date) -> String {
        let t = start.timeIntervalSince(now)
        if t > 0 { return "Starts in" }
        return t > -60 ? "Starting" : "Started"
    }
}

private func timeRange(_ e: CalendarEvent) -> String {
    "\(e.start.shortTime) – \(e.end.shortTime)"
}

// MARK: - Heads-up card

/// Non-intrusive card in the top-right corner, on an SK-1 plate: calendar colour accent, LCD countdown, Join / Snooze / Dismiss.
struct HeadsUpAlertCard: View {
    enum Mode { case upcoming, stillJoining }

    let event: CalendarEvent
    let mode: Mode
    let actions: AlertActions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    private var accent: Color { Color(hex: event.colorHex) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in card(now: ctx.date) }
            .frame(width: 360)
            .padding(18) // room for the shadow and the slide
            .offset(x: shown || reduceMotion ? 0 : 80)
            .opacity(shown ? 1 : 0)
            .onAppear {
                withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.38, dampingFraction: 0.82)) { shown = true }
            }
    }

    private func card(now: Date) -> some View {
        HStack(spacing: 0) {
            Rectangle().fill(accent).frame(width: 5)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    lcd(now: now)
                    Button(action: actions.dismiss) { Image(systemName: "xmark") }
                        .buttonStyle(.sk1Key(.round, size: .small))
                        .keyboardShortcut(.cancelAction)
                        .help("Dismiss (Esc)")
                        .accessibilityLabel("Dismiss")
                }
                Text(event.title).font(.headline).lineLimit(2)
                HStack(spacing: 8) {
                    Label(timeRange(event), systemImage: "clock")
                    if let loc = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                        Label(loc, systemImage: "mappin.and.ellipse").lineLimit(1)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    JoinButton(event: event, key: .orange, action: actions.join).keyboardShortcut(.defaultAction)
                    switch mode {
                    case .upcoming:
                        Menu("Snooze") {
                            ForEach(MeetingGuardianManager.snoozePresets, id: \.self) { m in
                                Button("\(m) minute\(m == 1 ? "" : "s")") { actions.snooze(m) }
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        Button("Dismiss", action: actions.dismiss).buttonStyle(.sk1Key())
                    case .stillJoining:
                        Button("I'm not joining", action: actions.notJoining).buttonStyle(.sk1Key())
                    }
                }
            }
            .padding(14)
        }
        .background(SKPlate { Color.clear })
        .clipShape(RoundedRectangle(cornerRadius: SK1.Metrics.plateRadius, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
    }

    /// Seven-segment countdown before the start; after it, short text ("NOW", "3 MIN AGO") with a blinking red lamp.
    private func lcd(now: Date) -> some View {
        let clock = AlertCountdown.clock(until: event.start, now: now)
        let upcoming = event.start > now
        let caption: String
        switch mode {
        case .stillJoining: caption = "Still joining?"
        case .upcoming: caption = AlertCountdown.caption(until: event.start, now: now)
        }
        return SK1CountdownLCD(caption: caption,
                               digits: upcoming ? clock : nil,
                               text: upcoming ? nil : clock,
                               live: !upcoming,
                               height: 36,
                               accessibilityText: header(now: now))
    }

    private func header(now: Date) -> String {
        switch mode {
        case .stillJoining:
            return "Started \(AlertCountdown.clock(until: event.start, now: now)) · Are you still joining?"
        case .upcoming:
            let clock = AlertCountdown.clock(until: event.start, now: now)
            return event.start > now ? "Starts in \(clock)" : (clock == "Now" ? "Starting now" : "Started \(clock)")
        }
    }
}

// MARK: - Hard alert

/// How loudly the takeover's backdrop and lamp are drawn as the start nears: calm, then amber, then a blinking orange
/// glow in the last two minutes, and red once the meeting is under way.
enum TakeoverMood: Equatable {
    case calm, amber, imminent, live

    static let amberWindow: TimeInterval = 5 * 60
    static let imminentWindow: TimeInterval = 2 * 60

    static func of(start: Date, now: Date) -> TakeoverMood {
        let lead = start.timeIntervalSince(now)
        if lead <= 0 { return .live }
        if lead <= imminentWindow { return .imminent }
        if lead <= amberWindow { return .amber }
        return .calm
    }

    var color: Color {
        switch self {
        case .calm: return Color(sk1Hex: SK1.teal)
        case .amber: return Color(sk1Hex: SK1.amber)
        case .imminent: return Color(sk1Hex: SK1.orange)
        case .live: return Color(sk1Hex: SK1.recRed)
        }
    }

    var lamp: SKLampColor {
        switch self {
        case .calm: return .success
        case .amber, .imminent: return .warning
        case .live: return .danger
        }
    }

    var blinks: Bool { self == .imminent || self == .live }
}

/// The full-screen takeover, shown on every display: an SK-1 console on a dimmed screen, with a giant seven-segment
/// countdown, the meeting, its keys, and (when there's anything to say) a briefing panel beside it.
struct HardAlertView: View {
    let event: CalendarEvent
    let actions: AlertActions
    /// The copy on the focused display shows the keyboard hint.
    var takesFocus = true
    /// Who's coming, the last meeting like this one, the invite's links and notes.
    var brief: PreFlightBrief? = nil
    var calendarName: String? = nil
    /// You aren't on the guest list: someone else's event on a calendar you can see.
    var notYours = false
    @ObservedObject private var todos: TodoStore = .shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    private var accent: Color { Color(hex: event.colorHex) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let mood = TakeoverMood.of(start: event.start, now: ctx.date)
            // Blinks by the second; a steady glow with Reduce Motion.
            let pulse = !mood.blinks || reduceMotion || Int(ctx.date.timeIntervalSince1970) % 2 == 0
            ZStack {
                backdrop(mood: mood, pulse: pulse)
                console(now: ctx.date, mood: mood)
                    .frame(maxWidth: showsBriefing ? 1200 : 780)
                    .padding(48)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(shown ? 1 : 0)
        .scaleEffect(shown || reduceMotion ? 1 : 1.03)
        .onAppear { withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.28)) { shown = true } }
    }

    private var showsBriefing: Bool {
        guard let brief else { return false }
        return !brief.isEmpty || !openFollowUps(for: event).isEmpty
    }

    // MARK: Backdrop

    /// A dark scrim tinted with the calendar's colour, its edge glowing in the mood's colour.
    private func backdrop(mood: TakeoverMood, pulse: Bool) -> some View {
        ZStack {
            Color.black.opacity(0.82)
            RadialGradient(colors: [accent.opacity(0.35), .clear], center: .top, startRadius: 0, endRadius: 900)
            Rectangle()
                .strokeBorder(mood.color.opacity(pulse ? (mood == .calm ? 0.35 : 0.9) : 0.25), lineWidth: mood == .calm ? 4 : 10)
                .blur(radius: mood == .calm ? 2 : 6)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: pulse)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    // MARK: Console

    private func console(now: Date, mood: TakeoverMood) -> some View {
        HStack(alignment: .top, spacing: 0) {
            mainColumn(now: now, mood: mood)
                .padding(28)
                .frame(maxWidth: 780)
            if showsBriefing, let brief {
                SKGroove(.vertical)
                TakeoverBriefing(event: event, brief: brief, followUps: openFollowUps(for: event),
                                 lastFollowUps: brief.lastTime.map(openFollowUps(for:)) ?? [], openLink: open)
                    .frame(width: 400)
                    .padding(.vertical, 28).padding(.horizontal, 22)
            }
        }
        .background(SKPlate(radius: 18) { Color.clear })
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: mood.color.opacity(mood == .calm ? 0.15 : 0.45), radius: 40)
        .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
    }

    private func mainColumn(now: Date, mood: TakeoverMood) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            countdown(now: now, mood: mood)
            Text(event.title)
                .font(.system(size: 34, weight: .bold))
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            details
            if notYours { notYoursNote }
            keys
            if takesFocus {
                Text(event.meetURL != nil ? "Return to join · Esc to dismiss" : "Return or Esc to dismiss")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3).fill(accent).frame(width: 12, height: 12).accessibilityHidden(true)
            SKCaption(calendarName ?? "Meeting Guardian", tone: .soft)
            Spacer(minLength: 8)
            if notYours { SKChip("NOT INVITED", height: 18) }
        }
    }

    /// The seven-segment countdown; after the start, "NOW" or "3 MIN AGO".
    private func countdown(now: Date, mood: TakeoverMood) -> some View {
        let upcoming = event.start > now
        let clock = AlertCountdown.clock(until: event.start, now: now)
        let ink = Color(sk1Hex: SK1.lcdInk)
        return SKLCD {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    SKLamp(color: mood.lamp, lit: true, glow: 0, size: 9, blinking: mood.blinks && !reduceMotion)
                    Text(AlertCountdown.caption(until: event.start, now: now).uppercased())
                        .font(.system(size: 13, weight: .heavy)).tracking(1.6).foregroundStyle(ink)
                    Text(timeRange(event)).font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(ink.opacity(0.75))
                }
                Spacer(minLength: 12)
                if upcoming {
                    SKSevenSegment(clock, digitHeight: 92, spacing: 8)
                        .fixedSize()
                } else {
                    Text(clock.uppercased())
                        .font(.system(size: 64, weight: .heavy, design: .monospaced))
                        .foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.5)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 18)
        }
        .frame(height: 140)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(upcoming ? "Starts in \(TimeUntilFormatter.string(until: event.start, now: now))"
                                 : (clock == "Now" ? "Starting now" : "Started \(clock)")))
    }

    private var details: some View {
        HStack(spacing: 18) {
            if let loc = event.location?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                Label(loc, systemImage: "mappin.and.ellipse").lineLimit(1)
            }
            if !event.attendees.isEmpty {
                Label("\(event.attendees.count) \(event.attendees.count == 1 ? "person" : "people")", systemImage: "person.2")
            }
            if let org = event.organizer, !org.isEmpty {
                Label(org, systemImage: "person.crop.circle").lineLimit(1)
            }
        }
        .font(.title3).foregroundStyle(.secondary)
    }

    private var notYoursNote: some View {
        HStack(alignment: .top, spacing: 8) {
            SKLamp(color: .warning, lit: true, size: 7)
            Text("You\u{2019}re not on the guest list, so this looks like someone else\u{2019}s event. Mute its calendar, or set "
                 + "Other people\u{2019}s events in Settings \u{203A} Meeting Guardian.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Keys

    private var keys: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom, spacing: 12) {
                SKKeyTray(caption: event.meetURL != nil ? "Join" : "Ready") {
                    if event.meetURL != nil {
                        JoinButton(event: event, key: .orange, action: actions.join).keyboardShortcut(.defaultAction)
                    } else {
                        Button("Got it", action: actions.dismiss).buttonStyle(.sk1Key(.orange)).keyboardShortcut(.defaultAction)
                    }
                }
                SKKeyTray(caption: "Snooze") {
                    HStack(spacing: 6) {
                        ForEach(MeetingGuardianManager.snoozePresets, id: \.self) { m in
                            Button("\(m) min") { actions.snooze(m) }.buttonStyle(.sk1Key())
                                .accessibilityLabel("Snooze \(m) minute\(m == 1 ? "" : "s")")
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button("I\u{2019}m not joining", action: actions.notJoining).buttonStyle(.sk1Key(size: .small))
                    .help("No more alerts for this meeting")
                Button { actions.muteCalendar() } label: { Label("Mute calendar", systemImage: "bell.slash") }
                    .buttonStyle(.sk1Key(size: .small))
                    .help("No more alerts from \(calendarName ?? "this calendar"); turn it back on in Settings \u{203A} Meeting Guardian")
                Spacer(minLength: 8)
                Button("Dismiss", action: actions.dismiss).buttonStyle(.sk1Key(.charcoal, size: .small))
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    // MARK: Briefing helpers

    private func openFollowUps(for e: CalendarEvent) -> [TodoItem] {
        guard todos.access == .granted else { return [] }
        return Todos.followUps(for: e, in: todos.items).filter { !$0.isDone }
    }

    /// Opens an invite link and gets out of the way, so the page isn't hidden behind the takeover.
    private func open(_ url: URL) {
        NSWorkspace.shared.open(url)
        actions.dismiss()
    }
}

/// The takeover's side panel: what to know walking in. Who's coming, the last meeting like this one (and what you said
/// you'd do after it), your to-dos for this one, the invite's notes and links.
struct TakeoverBriefing: View {
    let event: CalendarEvent
    let brief: PreFlightBrief
    /// Open to-dos that came out of this meeting.
    let followUps: [TodoItem]
    /// Open to-dos that came out of the last meeting like this one.
    let lastFollowUps: [TodoItem]
    let openLink: (URL) -> Void

    private static let maxPeople = 6

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SK1.Metrics.groupSpacing) {
                SKCaption("Briefing", tone: .soft, style: SK1.TypeScale.indicator)
                if !brief.people.isEmpty { people }
                if let last = brief.lastTime { lastTime(last) }
                if !followUps.isEmpty { section("Your to-dos for this one") { todoList(followUps) } }
                if let notes = brief.notes { section("From the invite") { Text(notes).font(.callout).fixedSize(horizontal: false, vertical: true).padding(10) } }
                if !brief.links.isEmpty { links }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
        .frame(maxHeight: 620)
    }

    private func section<Content: View>(_ caption: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: SK1.Metrics.captionToWell) {
            SKCaption(caption, tone: .soft)
            SKWell { content().frame(maxWidth: .infinity, alignment: .leading) }
        }
    }

    private var people: some View {
        let shown = brief.people.prefix(Self.maxPeople)
        let more = brief.people.count - shown.count
        let going = brief.people.filter { $0.response == .accepted }.count
        return section("\(brief.people.count) invited · \(going) going") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, p in
                    HStack(spacing: 8) {
                        Text(p.initials)
                            .font(.system(size: 10, weight: .heavy))
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color(hex: event.colorHex).opacity(0.25)))
                            .accessibilityHidden(true)
                        Text(p.displayName).font(.callout).lineLimit(1)
                        if p.isOrganizer { SKChip("HOST", height: 14) }
                        Spacer(minLength: 4)
                        Image(systemName: p.response.symbol).foregroundStyle(.secondary)
                            .help(p.response.label).accessibilityLabel(p.response.label)
                    }
                    .accessibilityElement(children: .combine)
                }
                if more > 0 { Text("+\(more) more").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(10)
        }
    }

    private func lastTime(_ last: CalendarEvent) -> some View {
        section(brief.match?.label ?? "Last time") {
            VStack(alignment: .leading, spacing: 6) {
                Label(last.title, systemImage: "clock.arrow.circlepath").font(.callout.weight(.semibold)).lineLimit(2)
                Text("\(last.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())), "
                     + RelativeTimeFormatter.string(for: last.start, relativeTo: Date()))
                    .font(.caption).foregroundStyle(.secondary)
                if !lastFollowUps.isEmpty {
                    SKGroove()
                    Text("You said you\u{2019}d\u{2026}").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(lastFollowUps) { TodoRow(item: $0) }
                }
            }
            .padding(10)
        }
    }

    private func todoList(_ items: [TodoItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) { ForEach(items) { TodoRow(item: $0) } }.padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var links: some View {
        VStack(alignment: .leading, spacing: SK1.Metrics.captionToWell) {
            SKCaption("Links", tone: .soft)
            ForEach(brief.links) { link in
                Button { openLink(link.url) } label: {
                    Label(link.label, systemImage: "arrow.up.forward.square").lineLimit(1)
                }
                .buttonStyle(.sk1Key(size: .small))
                .help("Open \(link.url.absoluteString) and close this screen")
            }
        }
    }
}
