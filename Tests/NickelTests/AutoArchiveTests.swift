import XCTest
@testable import Nickel

final class AutoArchiveTests: XCTestCase {
    private var directory: URL!
    private var store: NoteStore!
    private let settingsKeys = ["autoArchive", "autoArchiveDays"]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        settingsKeys.forEach(UserDefaults.standard.removeObject(forKey:))
    }

    override func tearDownWithError() throws {
        store = nil
        try FileManager.default.removeItem(at: directory)
        settingsKeys.forEach(UserDefaults.standard.removeObject(forKey:))
    }

    private func daysAgo(_ days: Int, plus seconds: TimeInterval = 0) -> Date {
        Calendar.current.date(byAdding: .day, value: -days, to: now)!.addingTimeInterval(seconds)
    }

    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func note(_ text: String, created: Date, modified: Date? = nil, done: Bool = false, archived: Date? = nil) -> Note {
        Note(id: UUID(), text: text, listName: nil, isDone: done, createdAt: created, sourceApp: nil,
             archivedAt: archived, modifiedAt: modified)
    }

    /// Seeds the store through its on-disk format, the only way to get notes
    /// with past dates into it.
    private func load(_ notes: [Note]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let url = directory.appendingPathComponent("notes.json")
        try encoder.encode(notes).write(to: url)
        store = NoteStore(fileURL: url)
    }

    func testEachNoteGoesByItsOwnCreationDate() throws {
        try load([
            note("new", created: daysAgo(6)),
            note("almost", created: daysAgo(7, plus: 60)),
            note("exact", created: daysAgo(7)),
            note("old done", created: daysAgo(30), done: true),
        ])

        store.archiveNotes(untouchedForDays: 7, now: now)

        XCTAssertEqual(store.activeNotes.map(\.text), ["new", "almost"])
        XCTAssertEqual(Set(store.archivedNotes.map(\.text)), ["exact", "old done"])
    }

    func testAnEditRestartsTheCount() throws {
        try load([
            note("edited recently", created: daysAgo(100), modified: daysAgo(2)),
            note("edited long ago", created: daysAgo(100), modified: daysAgo(8)),
        ])

        store.archiveNotes(untouchedForDays: 7, now: now)

        XCTAssertEqual(store.activeNotes.map(\.text), ["edited recently"])
    }

    func testPutBackRestartsTheCount() throws {
        try load([note("a", created: daysAgo(3_000))])
        store.archiveNotes(untouchedForDays: 7)
        XCTAssertEqual(store.archivedNotes.count, 1)

        store.restore(ids: [store.notes[0].id])
        store.archiveNotes(untouchedForDays: 7)

        XCTAssertEqual(store.activeNotes.count, 1)
    }

    func testNoteBeingEditedIsLeftAlone() throws {
        let editing = note("editing", created: daysAgo(30))
        try load([editing, note("other", created: daysAgo(30))])

        store.archiveNotes(untouchedForDays: 7, except: editing.id, now: now)

        XCTAssertEqual(store.activeNotes.map(\.text), ["editing"])
    }

    func testNotesAlreadyInTheLogbookKeepTheirStamp() throws {
        let stamp = daysAgo(20)
        try load([note("a", created: daysAgo(30), archived: stamp)])

        store.archiveNotes(untouchedForDays: 7, now: now)

        XCTAssertEqual(store.notes[0].archivedAt, stamp)
    }

    func testNonPositiveDaysDoNothing() throws {
        try load([note("a", created: daysAgo(30))])

        store.archiveNotes(untouchedForDays: 0, now: now)

        XCTAssertEqual(store.activeNotes.count, 1)
    }

    func testSettingIsOffByDefaultAndClampsDays() {
        XCTAssertFalse(PanelSettings.autoArchive)
        XCTAssertEqual(PanelSettings.autoArchiveDays, PanelSettings.defaultAutoArchiveDays)

        PanelSettings.autoArchiveDays = 0
        XCTAssertEqual(PanelSettings.autoArchiveDays, 1)
        PanelSettings.autoArchiveDays = 99_999
        XCTAssertEqual(PanelSettings.autoArchiveDays, 3_650)
    }
}

final class TidyGateTests: XCTestCase {
    /// With sync on, the limit waits until the notes are up to date, and
    /// never takes the note being edited.
    func testLimitWaitsUntilTidyingIsAllowed() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = NoteStore(fileURL: url)
        store.canTidy = { false }
        store.liveNoteLimit = 1
        ["a", "b", "c"].forEach { store.add(text: $0, sourceApp: nil) }
        XCTAssertEqual(store.notes.filter { $0.archivedAt == nil }.count, 3)

        store.canTidy = { true }
        let editing = store.notes.first { $0.text == "a" }!.id
        store.applyLiveNoteLimit(except: editing)
        let live = store.notes.filter { $0.archivedAt == nil }
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(live.first?.id, editing)
    }
}
