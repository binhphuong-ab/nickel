import Foundation

/// The client half of the Nickel sync protocol (PROTOCOL.md in the server's
/// repo), as plain values: what was last synced, what changed since, and how
/// a response folds into the local notes. No networking and no store access,
/// so all of it is testable.
struct SyncState: Codable, Equatable {
    struct Record: Codable, Equatable {
        var rev: Int
        /// Canonical JSON as last synced; nil once deleted.
        var body: String?
    }

    /// A local change not yet confirmed by the server. `changedAt` is when
    /// it was made, not when it was sent: offline edits must not beat newer
    /// ones made elsewhere just because they arrive later.
    struct Pending: Codable, Equatable {
        var changedAt: Int
        var body: String?
    }

    /// The server database this state belongs to; a different one answers
    /// with `reset`.
    var serverId: String?
    var rev = 0
    var records: [String: Record] = [:]
    var pending: [String: Pending] = [:]

    static let metaID = "meta"

    /// The list rules shared by all devices.
    struct Settings: Codable, Equatable {
        var maxLiveNotes: Int
        var autoArchive: Bool
        var autoArchiveDays: Int
    }

    struct PendingSettings: Codable, Equatable {
        var changedAt: Int
        var value: Settings
    }

    /// As last synced. Optional, so state files from before settings synced
    /// still load.
    var settings: Settings?
    var settingsRev: Int?
    var pendingSettings: PendingSettings?

    struct Meta: Codable, Equatable {
        var sections: [String]
        var order: [String]
    }

    // MARK: - Wire format

    struct Request: Encodable {
        struct Change: Encodable {
            var id: String
            var changedAt: Int
            var baseRev: Int
            var deleted: Bool
            var note: Note?
        }
        struct MetaChange: Encodable {
            var changedAt: Int
            var baseRev: Int
            var sections: [String]
            var order: [String]
        }
        struct SettingsChange: Encodable {
            var changedAt: Int
            var baseRev: Int
            var maxLiveNotes: Int
            var autoArchive: Bool
            var autoArchiveDays: Int
        }
        var serverId: String?
        var since: Int
        var changes: [Change]
        var meta: MetaChange?
        var settings: SettingsChange?
    }

    struct Response: Decodable {
        struct Change: Decodable {
            var id: String
            var rev: Int
            var deleted: Bool
            var note: Note?
        }
        struct MetaRecord: Decodable {
            var rev: Int
            var sections: [String]
            var order: [String]
        }
        struct SettingsRecord: Decodable {
            var rev: Int
            var maxLiveNotes: Int
            var autoArchive: Bool
            var autoArchiveDays: Int
        }
        var serverId: String?
        var rev: Int
        var reset: Bool?
        var changes: [Change]
        var meta: MetaRecord?
        var settings: SettingsRecord?
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private static func canonical<T: Encodable>(_ value: T) -> String {
        // Encoding these plain values can't fail.
        String(decoding: (try? encoder.encode(value)) ?? Data(), as: UTF8.self)
    }

    /// Canonical JSON for everything that syncs, keyed by record id.
    static func bodies(notes: [Note], sections: [String]) -> [String: String] {
        var bodies = Dictionary(notes.map { ($0.id.uuidString, canonical($0)) }, uniquingKeysWith: { first, _ in first })
        bodies[metaID] = canonical(Meta(sections: sections, order: notes.map(\.id.uuidString)))
        return bodies
    }

    // MARK: - Local changes

    /// Compares the store with what was last synced and stamps anything
    /// newly different with `now` — or, for a record never synced from here,
    /// with the note's own latest date (0 for the order and sections), so a
    /// device joining late can't overrule what's already shared. Call it soon after a change, so the stamp
    /// is close to when the change was made.
    mutating func recordLocalChanges(notes: [Note], sections: [String], now: Date = Date()) {
        let bodies = Self.bodies(notes: notes, sections: sections)
        let stamp = Int(now.timeIntervalSince1970 * 1000)
        let firstStamps = Dictionary(notes.map { note in
            let latest = [note.createdAt, note.modifiedAt, note.archivedAt, note.completedAt].compactMap { $0 }.max()!
            return (note.id.uuidString, Int(latest.timeIntervalSince1970 * 1000))
        }, uniquingKeysWith: { first, _ in first })

        for id in Set(bodies.keys).union(records.keys).union(pending.keys) {
            let body = bodies[id]
            if body == records[id]?.body {
                pending[id] = nil
            } else if pending[id] == nil || pending[id]?.body != body {
                let changedAt = records[id] == nil ? firstStamps[id] ?? 0 : stamp
                pending[id] = Pending(changedAt: changedAt, body: body)
            }
        }
    }

    /// Everything pending, as one request. Call `recordLocalChanges` first.
    func request(notes: [Note], sections: [String]) -> Request {
        let notesByID = Dictionary(notes.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        var request = Request(serverId: serverId, since: rev, changes: [], meta: nil)
        for (id, change) in pending.sorted(by: { $0.key < $1.key }) {
            let baseRev = records[id]?.rev ?? 0
            if id == Self.metaID {
                request.meta = .init(
                    changedAt: change.changedAt, baseRev: baseRev, sections: sections, order: notes.map(\.id.uuidString)
                )
            } else {
                request.changes.append(.init(
                    id: id, changedAt: change.changedAt, baseRev: baseRev,
                    deleted: change.body == nil, note: notesByID[id]
                ))
            }
        }
        if let pendingSettings {
            let value = pendingSettings.value
            request.settings = .init(
                changedAt: pendingSettings.changedAt, baseRev: settingsRev ?? 0, maxLiveNotes: value.maxLiveNotes,
                autoArchive: value.autoArchive, autoArchiveDays: value.autoArchiveDays
            )
        }
        return request
    }

    /// As `recordLocalChanges`, for the settings: never synced ones are
    /// stamped 0, so they only count if the server has none.
    mutating func recordLocalSettings(_ current: Settings, now: Date = Date()) {
        if current == settings {
            pendingSettings = nil
        } else if pendingSettings?.value != current {
            let stamp = settings == nil && pendingSettings == nil ? 0 : Int(now.timeIntervalSince1970 * 1000)
            pendingSettings = PendingSettings(changedAt: stamp, value: current)
        }
    }

    /// Records the server's settings and returns them if this device should
    /// switch to them; ones changed here since the request was built stay.
    mutating func applySettings(_ response: Response, sent: Settings, current: Settings, now: Date = Date()) -> Settings? {
        guard let reply = response.settings else { return nil }
        let value = Settings(
            maxLiveNotes: reply.maxLiveNotes, autoArchive: reply.autoArchive, autoArchiveDays: reply.autoArchiveDays
        )
        settings = value
        settingsRev = reply.rev
        let adopts = current == sent && current != value
        recordLocalSettings(adopts ? value : current, now: now)
        return adopts ? value : nil
    }

    // MARK: - Applying a response

    /// Folds `response` into the notes and sections as they are now.
    /// `sent` is `bodies(…)` from when the request was built: a record that
    /// has changed locally since then keeps its local version and stays
    /// pending for the next round.
    mutating func apply(
        _ response: Response, sent: [String: String], notes: [Note], sections: [String], now: Date = Date()
    ) -> (notes: [Note], sections: [String]) {
        let current = Self.bodies(notes: notes, sections: sections)
        var result = notes
        var resultSections = sections

        for change in response.changes {
            let body = change.deleted ? nil : change.note.map(Self.canonical)
            records[change.id] = Record(rev: change.rev, body: body)
            guard current[change.id] == sent[change.id], current[change.id] != body else { continue }
            let index = result.firstIndex { $0.id.uuidString == change.id }
            if let note = change.note, !change.deleted {
                if let index { result[index] = note } else { result.append(note) }
            } else if let index {
                result.remove(at: index)
            }
        }

        // The server's order wins; notes it doesn't mention go on top,
        // latest first. Sections merge three-way, so ones added or removed
        // on two devices at once all survive. Nothing to do when the server
        // simply took the version we sent.
        var order = notes.map(\.id.uuidString)
        if let meta = response.meta {
            let base = records[Self.metaID]?.body
                .flatMap { try? Self.decoder.decode(Meta.self, from: Data($0.utf8)) }?.sections ?? []
            let body = Self.canonical(Meta(sections: meta.sections, order: meta.order))
            records[Self.metaID] = Record(rev: meta.rev, body: body)
            if body != sent[Self.metaID] {
                order = meta.order
                let removedHere = Set(base).subtracting(sections)
                let addedHere = sections.filter { !base.contains($0) && !meta.sections.contains($0) }
                resultSections = meta.sections.filter { !removedHere.contains($0) } + addedHere
            }
        }
        let positions = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let sorted = result.enumerated().sorted { lhs, rhs in
            switch (positions[lhs.element.id.uuidString], positions[rhs.element.id.uuidString]) {
            case let (left?, right?): return left < right
            case (nil, _?): return true
            case (_?, nil): return false
            case (nil, nil):
                let (left, right) = (lhs.element.lastTouchedAt, rhs.element.lastTouchedAt)
                return left != right ? left > right : lhs.offset < rhs.offset
            }
        }.map(\.element)

        // A live note's section always exists, as in `NoteStore.repaired`.
        for name in sorted.filter({ $0.archivedAt == nil }).compactMap(\.listName) where !resultSections.contains(name) {
            resultSections.append(name)
        }

        rev = response.rev
        serverId = response.serverId
        recordLocalChanges(notes: sorted, sections: resultSections, now: now)
        return (sorted, resultSections)
    }
}
