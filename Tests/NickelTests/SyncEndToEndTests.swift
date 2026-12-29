import XCTest
@testable import Nickel

/// Two stores syncing through a real server. Skipped unless
/// `NICKEL_SYNC_TEST_URL`/`NICKEL_SYNC_TEST_TOKEN` point at a throwaway one.
final class SyncEndToEndTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDown() {
        directories.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func device() throws -> (store: NoteStore, sync: SyncController) {
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["NICKEL_SYNC_TEST_URL"], let token = environment["NICKEL_SYNC_TEST_TOKEN"] else {
            throw XCTSkip("no test server")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        directories.append(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(["url": url, "token": token]).write(to: directory.appendingPathComponent("sync.json"))
        let store = NoteStore(fileURL: directory.appendingPathComponent("notes.json"))
        return (store, SyncController(store: store))
    }

    private func wait(for condition: @escaping () -> Bool, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(condition(), line: line)
    }

    /// Leaves its note on the shared test server, so it has to run last
    /// (XCTest goes by name).
    func testUploadsImages() throws {
        let mac = try device()
        let context = CGContext(
            data: nil, width: 3000, height: 1500, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let source = directories[0].appendingPathComponent("ảnh.png")
        let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
        try png.write(to: source)
        _ = mac.store.add(text: "", attachments: [(source, "ảnh.png", "public.png")], sourceApp: nil)
        let id = mac.store.notes[0].attachments[0].id.uuidString
        mac.sync.start()

        let environment = ProcessInfo.processInfo.environment
        var request = URLRequest(url: URL(string: environment["NICKEL_SYNC_TEST_URL"]! + "/v1/files/" + id)!)
        request.setValue("Bearer " + environment["NICKEL_SYNC_TEST_TOKEN"]!, forHTTPHeaderField: "Authorization")
        var image: NSBitmapImageRep?
        wait {
            URLSession.shared.dataTask(with: request) { data, _, _ in
                let found = data.flatMap(NSBitmapImageRep.init(data:))
                DispatchQueue.main.async { image = image ?? found }
            }.resume()
            return image != nil
        }
        XCTAssertEqual(image?.pixelsWide, 2048)
        XCTAssertEqual(image?.pixelsHigh, 1024)
        mac.sync.stop()
    }

    func testTwoDevices() throws {
        let mac = try device(), phone = try device()
        mac.store.createSection(named: "Việc")
        mac.store.add(text: "một", sourceApp: nil)
        mac.store.setActiveSection(nil)
        mac.store.add(text: "hai", sourceApp: nil)
        mac.sync.start()
        wait { if case .synced = mac.sync.status { return true } else { return false } }

        phone.store.add(text: "ba", sourceApp: nil)
        phone.sync.start()
        wait { phone.store.notes.count == 3 }
        XCTAssertEqual(phone.store.sections, ["Việc"])
        XCTAssertEqual(phone.store.notes.map(\.text), ["ba", "hai", "một"])

        wait { mac.sync.syncNow(); return mac.store.notes.map(\.text) == ["ba", "hai", "một"] }

        // Both sides worked out the joined order at once; let one win before
        // changing it again, since a concurrent reorder keeps the first.
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        phone.sync.syncNow()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        let id = mac.store.notes.first { $0.text == "một" }!.id
        phone.store.update(id: id, text: "một sửa")
        wait { mac.sync.syncNow(); return mac.store.notes.first?.text == "một sửa" }
        // Sections changed on both sides at once both survive.
        mac.store.createSection(named: "Mac")
        phone.store.createSection(named: "Điện thoại")
        wait {
            mac.sync.syncNow()
            phone.sync.syncNow()
            let all: Set = ["Việc", "Mac", "Điện thoại"]
            return Set(mac.store.sections) == all && mac.store.sections == phone.store.sections
        }
        mac.store.delete(ids: [id])
        wait { phone.sync.syncNow(); return phone.store.notes.map(\.text) == ["ba", "hai"] }
        mac.sync.stop()
        phone.sync.stop()
        XCTAssertEqual(
            SyncState.bodies(notes: mac.store.notes, sections: mac.store.sections),
            SyncState.bodies(notes: phone.store.notes, sections: phone.store.sections)
        )
    }
}
