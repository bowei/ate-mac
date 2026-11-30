import CryptoKit
import Foundation

struct EventReadState: Codable {
    private struct Revision: Codable, Equatable {
        let count: Int
        let lastSeen: Date
    }

    private var read: [String: Revision] = [:]

    private func key(_ event: GuestStats.Event) -> String {
        SHA256.hash(data: Data(event.id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func isRead(_ event: GuestStats.Event) -> Bool {
        read[key(event)] == Revision(count: event.count, lastSeen: event.lastSeen)
    }

    mutating func markRead(_ event: GuestStats.Event) {
        read[key(event)] = Revision(count: event.count, lastSeen: event.lastSeen)
    }

    mutating func markAllRead(_ events: [GuestStats.Event]) {
        for event in events { markRead(event) }
    }

    func unreadCount(_ events: [GuestStats.Event], now: Date = Date()) -> Int {
        events.filter { now.timeIntervalSince($0.lastSeen) < 3600 && !isRead($0) }.count
    }

    static func load(_ file: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    func save(_ file: URL) throws {
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}
