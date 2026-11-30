import Foundation
import Testing

@testable import AteMac

struct EventReadStateTests {
    private let now = Date(timeIntervalSince1970: 10_000)

    private func event(_ name: String, count: Int = 1, at: TimeInterval = 9_999) -> GuestStats.Event {
        GuestStats.Event(namespace: "ate-system", kind: "Pod", object: name,
                         reason: "Unhealthy", message: "Readiness probe failed",
                         count: count, lastSeen: Date(timeIntervalSince1970: at))
    }

    @Test func acknowledgingOneEventReducesBadgeAndRepeatsBecomeUnread() {
        let first = event("first")
        let second = event("second")
        var read = EventReadState()
        #expect(read.unreadCount([first, second], now: now) == 2)
        read.markRead(first)
        #expect(read.unreadCount([first, second], now: now) == 1)
        #expect(read.isRead(first))
        #expect(!read.isRead(second))
        #expect(!read.isRead(event("first", count: 2)))
        #expect(!read.isRead(event("first", at: 10_000)))
        read.markRead(event("first", count: 2))
        #expect(read.isRead(event("first", count: 2)))
    }

    @Test func acknowledgingAllClearsBadgeAndNewEventsBecomeUnread() {
        let events = [event("first"), event("second"), event("older", at: 6_399)]
        var read = EventReadState()
        #expect(read.unreadCount(events, now: now) == 2)
        read.markAllRead(events)
        #expect(read.unreadCount(events, now: now) == 0)
        #expect(events.allSatisfy { read.isRead($0) })
        #expect(read.unreadCount(events + [event("new")], now: now) == 1)
    }

    @Test func acknowledgementsSurviveReloadWithoutStoringEventMessages() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var read = try EventReadState.load(file)
        read.markRead(event("first"))
        try read.save(file)
        let restored = try EventReadState.load(file)
        #expect(restored.isRead(event("first")))
        #expect(!restored.isRead(event("first", count: 2)))
        #expect(!restored.isRead(event("second")))
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("Readiness probe failed"))
    }
}
