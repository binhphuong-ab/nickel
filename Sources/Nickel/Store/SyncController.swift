import AppKit
import Combine

/// Keeps the store in step with the user's own sync server. Off unless
/// `sync.json` (`{"url": "https://…", "token": "…"}`) sits next to
/// notes.json, so a store at another path (`NICKEL_STORE_PATH`, tests) never
/// syncs by accident.
///
/// Local changes are always saved first; sync only ever runs on top of the
/// saved notes, so being offline costs nothing. Main thread only.
final class SyncController: ObservableObject {
    enum Status: Equatable {
        case off
        case waiting
        case synced(Date)
        case failed(String)
    }

    @Published private(set) var status: Status = .off

    /// The note being edited inline, if any: a response that changes it is
    /// left for later, since replacing it would drop the unsaved text.
    var editingNoteID: () -> UUID? = { nil }

    /// The list settings to keep in step; nil (tests) leaves them out.
    var settings: (get: () -> SyncState.Settings, set: (SyncState.Settings) -> Void)?

    /// Called after every successful sync, when it's safe to tidy the list.
    var onSynced: () -> Void = {}

    /// Whether the notes here are known to be up to date. Archiving a note
    /// from an outdated copy could overrule an edit made on another device,
    /// so the list is only tidied while this holds. Always true without sync.
    var isCurrent: Bool {
        guard config != nil else { return true }
        if case .synced(let date) = status { return Date().timeIntervalSince(date) < 60 }
        return false
    }

    private struct Config: Decodable {
        var url: String
        var token: String
    }

    private let store: NoteStore
    private let session: URLSession
    private let stateURL: URL
    private let config: Config?
    private var state = SyncState()
    private var isSyncing = false
    private var needsAnotherRound = false
    private var waitTask: URLSessionDataTask?
    private var images: ImageUploader?
    private var timer: Timer?
    private var cancellables = Set<AnyCancellable>()

    init(store: NoteStore) {
        self.store = store
        let directory = store.fileURL.deletingLastPathComponent()
        stateURL = directory.appendingPathComponent("sync-state.json")
        config = (try? Data(contentsOf: directory.appendingPathComponent("sync.json")))
            .flatMap { try? JSONDecoder().decode(Config.self, from: $0) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
        if let config, let base = URL(string: config.url) {
            images = ImageUploader(store: store, session: session, base: base, token: config.token)
        }
    }

    func start() {
        guard config != nil else { return }
        status = .waiting

        // Notes missing because the file was unreadable, lost or emptied
        // must not go out as deletions: forget the last sync and fetch
        // everything again instead.
        if !store.notes.isEmpty, let data = try? Data(contentsOf: stateURL),
           let saved = try? SyncState.decoder.decode(SyncState.self, from: data) {
            state = saved
        }
        recordLocalChanges()

        // `@Published` fires before the value is set; the debounce also
        // moves this past the mutation.
        store.$notes.map { _ in () }
            .merge(with: store.$sections.map { _ in () })
            .dropFirst(2)
            .debounce(for: .seconds(1.5), scheduler: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                self.syncIfChanged()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: PanelSettings.maxLiveNotesDidChange)
            .merge(with: NotificationCenter.default.publisher(for: PanelSettings.autoArchiveDidChange))
            .debounce(for: .seconds(1.5), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.syncIfChanged() }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                self?.waitTask?.cancel() // its connection rarely survives sleep
                self?.syncNow()
            }
            .store(in: &cancellables)

        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.syncNow() }
        timer?.tolerance = 5
        syncNow()
    }

    /// Stamps last-second changes before quitting; they go out next launch.
    func stop() {
        guard config != nil else { return }
        timer?.invalidate()
        waitTask?.cancel()
        if store.saveNow() { recordLocalChanges() }
    }

    private func syncIfChanged() {
        recordLocalChanges()
        if !state.pending.isEmpty || state.pendingSettings != nil { syncNow() }
    }

    private func recordLocalChanges() {
        let before = state
        if let settings { state.recordLocalSettings(settings.get()) }
        state.recordLocalChanges(notes: store.notes, sections: store.sections)
        if state != before { saveState() }
    }

    func syncNow() {
        guard let config, !isSyncing else {
            needsAnotherRound = isSyncing
            return
        }
        guard let base = URL(string: config.url), base.scheme == "https" || base.host == "127.0.0.1" else {
            status = .failed("The server address must use https.")
            return
        }
        recordLocalChanges()

        let sent = SyncState.bodies(notes: store.notes, sections: store.sections)
        let sentSettings = settings?.get()
        var request = URLRequest(url: base.appendingPathComponent("v1/sync"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try SyncState.encoder.encode(state.request(notes: store.notes, sections: store.sections))
        } catch {
            status = .failed(error.localizedDescription)
            return
        }

        isSyncing = true
        session.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSyncing = false
                self.finish(data: data, response: response as? HTTPURLResponse, error: error, sent: sent, sentSettings: sentSettings)
                if self.needsAnotherRound {
                    self.needsAnotherRound = false
                    self.syncNow()
                }
            }
        }.resume()
    }

    private func finish(
        data: Data?, response: HTTPURLResponse?, error: Error?, sent: [String: String], sentSettings: SyncState.Settings?
    ) {
        if let error {
            status = .failed(error.localizedDescription)
            return
        }
        guard response?.statusCode == 200, let data else {
            status = .failed(response?.statusCode == 401
                ? "The server didn't accept the sync token."
                : "The server responded with status \(response?.statusCode ?? 0).")
            return
        }
        let reply: SyncState.Response
        do {
            reply = try SyncState.decoder.decode(SyncState.Response.self, from: data)
        } catch {
            status = .failed("The server sent something Nickel can't read.")
            return
        }

        if reply.reset == true {
            state = SyncState()
            images?.forgetServer()
            recordLocalChanges()
            needsAnotherRound = true
            return
        }

        // Dropping the response is safe: nothing was recorded, so the next
        // round asks for the same changes again.
        if let editing = editingNoteID()?.uuidString,
           let change = reply.changes.first(where: { $0.id == editing }),
           change.deleted || change.note?.archivedAt != nil {
            return
        }

        var next = state
        let merged = next.apply(reply, sent: sent, notes: store.notes, sections: store.sections)
        // Notes reach the disk before the record of having synced them.
        // The other way round, a crash in between would make them look
        // deleted here, and the next sync would delete them everywhere.
        guard store.applySync(notes: merged.notes, sections: merged.sections) else {
            status = .failed("Notes couldn't be saved.")
            return
        }
        var newSettings: SyncState.Settings?
        if let settings, let sentSettings {
            newSettings = next.applySettings(reply, sent: sentSettings, current: settings.get())
        }
        // Settings are stored before the record of having synced them, too.
        status = .synced(Date())
        let changed = state != next
        state = next
        if let newSettings { settings?.set(newSettings) }
        if changed { saveState() }
        onSynced()
        images?.run()
        waitForChanges()
    }

    /// Asks the server to answer as soon as another device changes something.
    /// Started again only by a successful sync or an unchanged answer, so an
    /// error falls back to the timer instead of looping.
    private func waitForChanges() {
        guard let config, waitTask == nil, let base = URL(string: config.url) else { return }
        var request = URLRequest(url: base.appendingPathComponent("v1/wait")
            .appending(queryItems: [URLQueryItem(name: "since", value: String(state.rev))]))
        request.timeoutInterval = 40
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        let task = session.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.waitTask = nil
                guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
                      let reply = try? JSONDecoder().decode(WaitReply.self, from: data) else { return }
                if reply.rev == self.state.rev { self.waitForChanges() } else { self.syncNow() }
            }
        }
        waitTask = task
        task.resume()
    }

    private struct WaitReply: Decodable {
        var rev: Int
    }

    private func saveState() {
        do {
            try SyncState.encoder.encode(state).write(to: stateURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        } catch {
            NSLog("SyncController: failed to save sync state: \(error)")
        }
    }
}
