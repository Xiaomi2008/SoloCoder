import Contacts
import EventKit
import XCTest
@testable import SoloCoder

@MainActor final class PhoneToolsTests: XCTestCase {
    private var asked: [PhoneAsk] = []
    private var drafts: [Draft] = []
    private var yes = true
    private lazy var tools = PhoneTools(approve: { self.asked.append($0); return self.yes }, open: { self.drafts.append($0); return "The user sent it." })

    private func run(_ name: String, _ arguments: [String: Any] = [:], _ skills: [PhoneSkill] = PhoneSkill.allCases) async throws -> String {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
        return try await tools.run(ToolCall(id: "", name: name, arguments: json), skills)
    }

    private func id(_ line: String) -> String { String(line.drop { $0 != "[" }.dropFirst().prefix(6)) }

    func testTimes() throws {
        let day = try XCTUnwrap(LocalTime.parse("2026-12-25"))
        XCTAssertTrue(day.dayOnly)
        for text in ["2026-12-25T18:00", "2026-12-25 18:00:00"] {
            let time = try XCTUnwrap(LocalTime.parse(text))
            XCTAssertFalse(time.dayOnly)
            XCTAssertEqual(time.date, Calendar.current.date(bySettingHour: 18, minute: 0, second: 0, of: day.date))
        }
        XCTAssertEqual(LocalTime.parse("2026-12-25T18:00:00Z")?.date, ISO8601DateFormatter().date(from: "2026-12-25T18:00:00Z"))
        XCTAssertNil(LocalTime.parse("tomorrow"))
        XCTAssertEqual(PhoneTools.days("Mon, wednesday"), [.monday, .wednesday])
    }

    func testWhatIsOffIsNotThere() async throws {
        XCTAssertTrue(PhoneTools.specs([]).isEmpty)
        let answer = try await run("calendar_add", ["title": "x", "start": "2026-12-25"], [.reminders])
        XCTAssertTrue(answer.hasPrefix("Error: there is no tool"), answer)
        XCTAssertTrue(asked.isEmpty)
        for skill in PhoneSkill.allCases {
            for spec in PhoneTools.specs([skill]) {
                XCTAssertEqual(PhoneTools.skill(of: ((spec["function"] as? [String: Any])?["name"] as? String) ?? ""), skill)
            }
        }
    }

    func testMessagesCarryTheirTimeOnlyWithPhoneTools() throws {
        let m = Message(role: .user, text: "hi", sent: Date(timeIntervalSince1970: 1_800_000_000))
        let without = String(decoding: try ServerClient.body(model: "m", effort: nil, messages: [m]), as: UTF8.self)
        let with = String(decoding: try ServerClient.body(model: "m", effort: nil, messages: [m], stamped: true), as: UTF8.self)
        XCTAssertFalse(without.contains("[Sent"))
        XCTAssertTrue(with.contains("[Sent "), with)
    }

    func testDrafts() async throws {
        XCTAssertTrue(PhoneTools.isAddress("a@b.com", email: true))
        XCTAssertTrue(PhoneTools.isAddress("+1 (555) 010-9999", email: false))
        XCTAssertFalse(PhoneTools.isAddress("Mom", email: false))
        XCTAssertFalse(PhoneTools.isAddress("5550109999", email: true))
        let answer = try await run("text_draft", ["to": "555-0100", "body": "Running late"])
        XCTAssertEqual(answer, "The user sent it.")
        XCTAssertEqual(drafts.first?.to, ["555-0100"])
        XCTAssertEqual(DraftSheet.link(Draft(isEmail: true, to: ["a@b.com"], subject: "Hi & bye", body: "x"))?.absoluteString, "mailto:a@b.com?subject=Hi%20%26%20bye&body=x")
    }

    /// With the simulator's own contacts, and `simctl privacy … grant contacts`.
    func testWhoItIsFor() async throws {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else { throw XCTSkip("no contacts access") }
        let kate = await PhoneTools.lookUp("Kate", email: false)
        XCTAssertEqual(kate.map(\.name), ["Kate Bell"])
        var answer = try await run("text_draft", ["to": "kate bell", "body": "Late"])
        XCTAssertEqual(drafts.last?.to, kate.map(\.address))
        XCTAssertFalse(answer.contains(kate.first?.address ?? "5"), "the number stays on the phone")
        answer = try await run("email_draft", ["to": "Nobody Atall", "body": "Hi"])
        XCTAssertEqual(drafts.last?.to, [])
        XCTAssertTrue(answer.contains("fill it in"), answer)
    }

    /// `xcrun simctl privacy … grant calendar/reminders dev.solocoder.ios` first.
    func testTheCalendar() async throws {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { throw XCTSkip("no calendar access") }
        let title = "Test \(UUID().uuidString.prefix(6))"
        let list = ["start": "2027-03-01", "end": "2027-03-31"]
        yes = false
        var answer = try await run("calendar_add", ["title": title, "start": "2027-03-01T10:00"])
        XCTAssertEqual(answer, PhoneTools.refused)
        answer = try await run("calendar_list", list)
        XCTAssertFalse(answer.contains(title), "refused, and there all the same")
        yes = true
        answer = try await run("calendar_add", ["title": title, "start": "2027-03-01T10:00", "repeat": "weekly", "location": "Cafe", "alert_minutes": "15"])
        XCTAssertTrue(answer.hasPrefix("Added"), answer)
        XCTAssertTrue(asked.last?.lines.contains("Repeats weekly") == true && asked.last?.lines.contains("Alert 15 minutes before") == true)

        func lines() async throws -> [String] { try await run("calendar_list", list).split(separator: "\n").map(String.init).filter { $0.contains(title) } }
        var found = try await lines()
        XCTAssertEqual(found.count, 5)
        // The second one, and no other.
        answer = try await run("calendar_change", ["id": id(found[1]), "start": "2027-03-08T14:00"])
        XCTAssertTrue(answer.contains("2027-03-08 14:00"), answer)
        XCTAssertTrue(asked.last?.lines.contains("Only this one of a repeating event.") == true)
        found = try await lines()
        XCTAssertEqual(found.filter { $0.contains("10:00") }.count, 4)
        XCTAssertEqual(found.filter { $0.contains("14:00") }.count, 1)
        yes = false
        answer = try await run("calendar_delete", ["id": id(found[0])])
        found = try await lines()
        XCTAssertEqual(found.count, 5)
        yes = true
        for line in found { _ = try await run("calendar_delete", ["id": id(line)]) }
        found = try await lines()
        XCTAssertTrue(found.isEmpty)
        answer = try await run("calendar_delete", ["id": "nothing"])
        XCTAssertTrue(answer.hasPrefix("Error:"))
    }

    func testReminders() async throws {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { throw XCTSkip("no reminders access") }
        let title = "Test \(UUID().uuidString.prefix(6))"
        var answer = try await run("reminder_add", ["title": title, "due": "2027-03-01T18:00"])
        XCTAssertTrue(answer.contains("2027-03-01 18:00"), answer)
        answer = try await run("reminders_list")
        var line = try XCTUnwrap(answer.split(separator: "\n").first { $0.contains(title) })
        yes = false
        _ = try await run("reminder_change", ["id": id(String(line)), "title": "Other"])
        answer = try await run("reminders_list")
        line = try XCTUnwrap(answer.split(separator: "\n").first { $0.contains(title) }, "a refused change stays out")
        yes = true
        _ = try await run("reminder_change", ["id": id(String(line)), "done": true])
        answer = try await run("reminders_list")
        XCTAssertFalse(answer.contains(title))
        _ = try await run("reminder_delete", ["id": id(String(line))])
        XCTAssertEqual(asked.last?.deletes, true)
    }

    /// Stopping the answer takes the question away and changes nothing.
    func testStoppedWhileAsking() async throws {
        let hanging = PhoneTools(approve: { _ in try await Task.sleep(for: .seconds(60)); return true }, open: { _ in "" })
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { throw XCTSkip("no reminders access") }
        let task = Task { try await hanging.run(ToolCall(id: "", name: "reminder_add", arguments: #"{"title":"never"}"#), [.reminders]) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        do { _ = try await task.value; XCTFail("it went on") } catch is CancellationError {}
    }
}
