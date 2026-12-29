import XCTest
@testable import Nickel

final class SyncStateTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    private func note(_ text: String, id: UUID = UUID(), at offset: TimeInterval = 0, section: String? = nil) -> Note {
        Note(id: id, text: text, listName: section, isDone: false, createdAt: base.addingTimeInterval(offset), sourceApp: nil)
    }

    private func change(_ note: Note, rev: Int) -> SyncState.Response.Change {
        .init(id: note.id.uuidString, rev: rev, deleted: false, note: note)
    }

    private func synced(_ notes: [Note], sections: [String] = []) -> SyncState {
        var state = SyncState()
        let response = SyncState.Response(
            rev: notes.count + 1,
            changes: notes.enumerated().map { change($1, rev: $0 + 1) },
            meta: .init(rev: notes.count + 1, sections: sections, order: notes.map(\.id.uuidString))
        )
        _ = state.apply(response, sent: SyncState.bodies(notes: notes, sections: sections), notes: notes, sections: sections)
        return state
    }

    private func settings(_ days: Int) -> SyncState.Settings {
        .init(maxLiveNotes: 12, autoArchive: true, autoArchiveDays: days)
    }

    private func reply(_ days: Int, rev: Int) -> SyncState.Response {
        .init(rev: rev, changes: [], settings: .init(rev: rev, maxLiveNotes: 12, autoArchive: true, autoArchiveDays: days))
    }

    func testSettingsSyncAndLaterChangeWins() {
        var state = SyncState()
        state.recordLocalSettings(settings(5))
        XCTAssertEqual(state.pendingSettings?.changedAt, 0)
        XCTAssertNil(state.applySettings(reply(5, rev: 1), sent: settings(5), current: settings(5)))
        XCTAssertNil(state.pendingSettings)

        XCTAssertEqual(state.applySettings(reply(7, rev: 2), sent: settings(5), current: settings(5)), settings(7))
        XCTAssertNil(state.pendingSettings)

        // Changed here while the request was out: stays, and goes out next.
        XCTAssertNil(state.applySettings(reply(8, rev: 3), sent: settings(7), current: settings(9), now: base))
        XCTAssertEqual(state.pendingSettings, .init(changedAt: 1_700_000_000_000, value: settings(9)))
        XCTAssertEqual(state.request(notes: [], sections: []).settings?.baseRev, 3)
    }

    func testStateFromBeforeSettingsStillLoads() throws {
        let old = Data(#"{"serverId":"x","rev":4,"records":{},"pending":{}}"#.utf8)
        XCTAssertEqual(try SyncState.decoder.decode(SyncState.self, from: old).rev, 4)
    }

    func testNothingPendingAfterASync() {
        XCTAssertTrue(synced([note("a"), note("b")], sections: ["Work"]).pending.isEmpty)
    }

    /// A device joining late must not overrule the shared order and sections.
    func testFirstSyncUsesTheNotesOwnDates() {
        let a = note("a")
        var state = SyncState()
        state.recordLocalChanges(notes: [a], sections: [])
        XCTAssertEqual(state.pending[SyncState.metaID]?.changedAt, 0)
        XCTAssertEqual(state.pending[a.id.uuidString]?.changedAt, 1_700_000_000_000)
    }

    func testChangeKeepsTheTimeItWasMade() {
        var a = note("a")
        var state = synced([a])
        a.text = "edited"
        state.recordLocalChanges(notes: [a], sections: [], now: base.addingTimeInterval(10))
        state.recordLocalChanges(notes: [a], sections: [], now: base.addingTimeInterval(500))
        XCTAssertEqual(state.pending[a.id.uuidString]?.changedAt, 1_700_000_010_000)
        XCTAssertEqual(state.request(notes: [a], sections: []).changes.first?.baseRev, 1)
    }

    func testRemovedNoteGoesOutAsDeletion() {
        let a = note("a"), b = note("b")
        var state = synced([a, b])
        state.recordLocalChanges(notes: [b], sections: [])
        let request = state.request(notes: [b], sections: [])
        XCTAssertEqual(request.changes.map(\.id), [a.id.uuidString])
        XCTAssertEqual(request.changes.first?.deleted, true)
        XCTAssertEqual(request.meta?.order, [b.id.uuidString])
    }

    func testRemoteChangesAndDeletionsApply() {
        var a = note("a")
        let b = note("b"), c = note("c", section: "Home")
        var state = synced([a, b])
        let sent = SyncState.bodies(notes: [a, b], sections: [])
        a.text = "a from phone"
        let response = SyncState.Response(rev: 9, changes: [
            change(a, rev: 7), .init(id: b.id.uuidString, rev: 8, deleted: true, note: nil), change(c, rev: 9),
        ])
        let result = state.apply(response, sent: sent, notes: [note("a", id: a.id), b], sections: [])
        XCTAssertEqual(result.notes.map(\.text), ["c", "a from phone"], "a note the order doesn't know goes on top")
        XCTAssertEqual(result.sections, ["Home"])
        XCTAssertEqual(state.rev, 9)
    }

    /// Edited here while the request was in flight: the local text stays and
    /// goes out next, based on the version just received.
    func testChangeMadeDuringTheRequestIsKept() {
        let original = note("a")
        var state = synced([original])
        let sent = SyncState.bodies(notes: [original], sections: [])
        var local = original, remote = original
        local.text = "typed here"
        remote.text = "typed there"
        let result = state.apply(
            .init(rev: 5, changes: [change(remote, rev: 5)]), sent: sent, notes: [local], sections: []
        )
        XCTAssertEqual(result.notes.map(\.text), ["typed here"])
        XCTAssertEqual(state.request(notes: result.notes, sections: []).changes.first?.baseRev, 5)
    }

    func testRemoteOrderApplies() {
        let a = note("a"), b = note("b")
        var state = synced([a, b])
        let response = SyncState.Response(
            rev: 9, changes: [], meta: .init(rev: 9, sections: ["Empty"], order: [b.id.uuidString, a.id.uuidString])
        )
        let result = state.apply(response, sent: SyncState.bodies(notes: [a, b], sections: []), notes: [a, b], sections: [])
        XCTAssertEqual(result.notes.map(\.text), ["b", "a"])
        XCTAssertEqual(result.sections, ["Empty"])
        XCTAssertTrue(state.pending.isEmpty)
    }

    func testSectionsChangedOnBothSidesMerge() {
        var state = synced([], sections: ["Keep", "Gone here"])
        let local = ["Keep", "New here"]
        let result = state.apply(
            .init(rev: 9, changes: [], meta: .init(rev: 9, sections: ["Keep", "Gone here", "New there"], order: [])),
            sent: SyncState.bodies(notes: [], sections: local), notes: [], sections: local
        )
        XCTAssertEqual(result.sections, ["Keep", "New there", "New here"])
        XCTAssertEqual(state.request(notes: [], sections: result.sections).meta?.baseRev, 9)
    }

    func testRemoteSectionRemovalApplies() {
        var state = synced([], sections: ["A", "B"])
        let result = state.apply(
            .init(rev: 9, changes: [], meta: .init(rev: 9, sections: ["A"], order: [])),
            sent: SyncState.bodies(notes: [], sections: ["A", "B"]), notes: [], sections: ["A", "B"]
        )
        XCTAssertEqual(result.sections, ["A"])
        XCTAssertTrue(state.pending.isEmpty)
    }

    func testStateRoundTrips() throws {
        let state = synced([note("a")])
        XCTAssertEqual(try SyncState.decoder.decode(SyncState.self, from: SyncState.encoder.encode(state)), state)
    }
}
