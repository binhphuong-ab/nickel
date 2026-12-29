import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Sends note images to the sync server so the phone can show them. Runs
/// after each successful sync, one image at a time; the originals stay here,
/// and what goes out is a copy of at most 2048 px as JPEG or PNG, which
/// every device can read. Other kinds of files aren't sent. Main thread only.
final class ImageUploader {
    private static let maxPixels = 2048
    private static let maxBytes = 7 * 1024 * 1024

    private let store: NoteStore
    private let session: URLSession
    private let base: URL
    private let token: String
    /// What the server has; nil until asked, and again after a reset.
    private var onServer: Set<String>?
    /// Unreadable here or refused by the server: not tried again this run.
    private var skipped: Set<String> = []
    private var isBusy = false

    init(store: NoteStore, session: URLSession, base: URL, token: String) {
        self.store = store
        self.session = session
        self.base = base.appendingPathComponent("v1/files")
        self.token = token
    }

    func forgetServer() { onServer = nil }

    /// Sends whatever is missing. An error waits for the next sync.
    func run() {
        guard !isBusy else { return }
        guard let onServer else { return fetchList() }
        for note in store.notes {
            for attachment in note.attachments {
                let id = attachment.id.uuidString
                guard !onServer.contains(id), !skipped.contains(id),
                      UTType(attachment.contentType)?.conforms(to: .image) == true else { continue }
                return send(id, from: store.url(for: attachment, in: note))
            }
        }
    }

    private func fetchList() {
        perform(request("GET", base)) { [weak self] status, data in
            guard let self, status == 200, let data,
                  let list = try? JSONDecoder().decode([String: [String]].self, from: data)["files"] else { return }
            self.onServer = Set(list)
            self.run()
        }
    }

    private func send(_ id: String, from file: URL) {
        isBusy = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let copy = Self.copy(of: file)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isBusy = false
                guard let copy else {
                    self.skipped.insert(id)
                    return self.run()
                }
                var request = self.request("PUT", self.base.appendingPathComponent(id))
                request.httpBody = copy
                request.timeoutInterval = 60
                self.perform(request) { [weak self] status, _ in
                    guard let self else { return }
                    switch status {
                    case 200: self.onServer?.insert(id)
                    case 400, 413: self.skipped.insert(id)
                    default: return
                    }
                    self.run()
                }
            }
        }
    }

    private func request(_ method: String, _ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func perform(_ request: URLRequest, then: @escaping (Int, Data?) -> Void) {
        isBusy = true
        session.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                self?.isBusy = false
                then((response as? HTTPURLResponse)?.statusCode ?? 0, data)
            }
        }.resume()
    }

    /// A JPEG, or a PNG if the image has transparency and that isn't too big.
    static func copy(of file: URL) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let opaque: [CGImageAlphaInfo] = [.none, .noneSkipFirst, .noneSkipLast]
        if !opaque.contains(image.alphaInfo), let png = encode(image, as: .png), png.count <= maxBytes { return png }
        return encode(image, as: .jpeg)
    }

    private static func encode(_ image: CGImage, as type: UTType) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
