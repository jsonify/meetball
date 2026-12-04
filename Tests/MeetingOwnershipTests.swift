import XCTest
@testable import Meetball

final class MeetingOwnershipTests: XCTestCase {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func ev(_ id: String, account: String = "Apple · Subscribed", people: [EventAttendee] = [], organizer: String? = nil,
            organizerIsSelf: Bool = false, calendarID: String = "work") -> CalendarEvent {
        CalendarEvent(id: id, calendarID: calendarID, accountEmail: account, title: id, start: start,
                      end: start.addingTimeInterval(1800), isAllDay: false, meetURL: nil, location: nil,
                      attendees: people.compactMap(\.email), htmlLink: nil, participants: people,
                      organizerIsSelf: organizerIsSelf, organizerEmail: organizer)
    }

    func guest(_ email: String, isSelf: Bool = false) -> EventAttendee {
        EventAttendee(email: email, name: nil, response: .accepted, isSelf: isSelf)
    }

    let me: Set<String> = ["jay@acme.com"]

    func testCoworkersEventIsSomeoneElses() {
        let e = ev("Sam's 1:1 with Lee", people: [guest("sam@acme.com"), guest("lee@acme.com")], organizer: "sam@acme.com")
        XCTAssertTrue(MeetingOwnership.isSomeoneElses(e, myEmails: me))
    }

    func testInvitedOrOrganizingIsYours() {
        XCTAssertFalse(MeetingOwnership.isSomeoneElses(ev("a", people: [guest("sam@acme.com"), guest("JAY@acme.com ")]), myEmails: me),
                       "your address on the list, any case")
        XCTAssertFalse(MeetingOwnership.isSomeoneElses(ev("b", people: [guest("sam@acme.com"), guest("x@y.z", isSelf: true)]), myEmails: me),
                       "the source marks you")
        XCTAssertFalse(MeetingOwnership.isSomeoneElses(ev("c", people: [guest("sam@acme.com")], organizerIsSelf: true), myEmails: me))
        XCTAssertFalse(MeetingOwnership.isSomeoneElses(ev("d", people: [guest("sam@acme.com")], organizer: "jay@acme.com"), myEmails: me),
                       "you organise it")
    }

    func testCantTellCountsAsYours() {
        XCTAssertFalse(MeetingOwnership.isSomeoneElses(ev("focus"), myEmails: me), "nobody listed")
        XCTAssertFalse(MeetingOwnership.isSomeoneElses(ev("e", people: [guest("sam@acme.com")]), myEmails: []), "your address unknown")
        XCTAssertFalse(MeetingOwnership.isSomeoneElses(ev("f", people: [guest("sam@acme.com")]), myEmails: ["jay@gmail.com"]),
                       "no address of yours at that place")
        XCTAssertFalse(MeetingOwnership.isSomeoneElses(ev("g", people: [guest("room@resource.calendar.google.com")]), myEmails: me),
                       "rooms don't count")
    }

    func testMyEmailsLearnsAccountsAndSelf() {
        let events = [ev("a", account: "me@gmail.com"),
                      ev("b", account: "Apple · jay@acme.com"),
                      ev("c", account: "Apple · iCloud", people: [guest("Jay.W@Acme.com", isSelf: true), guest("sam@acme.com")])]
        XCTAssertEqual(MeetingOwnership.myEmails(typed: [" Work@Acme.com ", "not an email"], events: events),
                       ["work@acme.com", "me@gmail.com", "jay@acme.com", "jay.w@acme.com"])
    }

    func testPolicyQuietsOtherPeoplesEvents() {
        let theirs = ev("theirs", people: [guest("sam@acme.com")], organizer: "sam@acme.com")
        let mine = ev("mine", people: [guest("sam@acme.com"), guest("jay@acme.com")])
        var p = AlertPolicy(defaultStyle: .hard, calendarRules: [], importanceRules: [], isPro: true,
                            notInvited: .off, myEmails: me)
        XCTAssertNil(p.style(for: theirs))
        XCTAssertEqual(p.reason(for: theirs), "not your meeting")
        XCTAssertEqual(p.style(for: mine), .hard)
        p.notInvited = .soft
        XCTAssertEqual(p.style(for: theirs), .soft)
        p.notInvited = nil
        XCTAssertEqual(p.style(for: theirs), .hard, "As usual: the normal rules")
        p.notInvited = .off
        p.alertOnEvents = [theirs.uid]
        XCTAssertEqual(p.style(for: theirs), .hard, "turned on by hand")
    }

    func testTakeoverMood() {
        XCTAssertEqual(TakeoverMood.of(start: start, now: start.addingTimeInterval(-600)), .calm)
        XCTAssertEqual(TakeoverMood.of(start: start, now: start.addingTimeInterval(-300)), .amber)
        XCTAssertEqual(TakeoverMood.of(start: start, now: start.addingTimeInterval(-90)), .imminent)
        XCTAssertEqual(TakeoverMood.of(start: start, now: start), .live)
    }

    func testNotInvitedSettingDecodesMissingAsOff() throws {
        let s = try JSONDecoder().decode(GuardianSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(s.notInvited, .off)
        XCTAssertEqual(s.myEmails, [])
        XCTAssertEqual(NotInvitedAlerts.usual.intensity, nil)
    }
}
