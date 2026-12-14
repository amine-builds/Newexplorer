import Foundation
import Vision

// Build 61: "Search inside files" also finds words written in pictures (JPEG, PNG and HEIC).
// Apple's Vision reads each picture once; the text is kept in Caches/picture-text.json, keyed by
// path, size and modified time, so the next search is instant and a changed picture is read again.
// Only folders are searched this way, not the Photos library.
final class PictureText: @unchecked Sendable {
    static let shared = PictureText(file: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("picture-text.json"))
    static let maxBytes = 50 * 1024 * 1024
    static let extensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif"]
    private static let maxEntries = 20_000
    private static let maxText = 4_000

    static func isPicture(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    private let lock = NSLock()
    private var texts: [String: String]
    private var dirty = false
    private let file: URL?
    private let read: (URL) -> String?

    init(file: URL?, read: @escaping (URL) -> String? = PictureText.recognize) {
        self.file = file
        self.read = read
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            texts = saved
        } else {
            texts = [:]
        }
    }

    static func key(_ url: URL, size: Int, date: Date?) -> String {
        "\(url.standardizedFileURL.path)|\(size)|\(Int(date?.timeIntervalSince1970 ?? 0))"
    }

    /// True when the picture's text contains the query, ignoring case and accents.
    func contains(_ url: URL, size: Int, date: Date?, query: String) -> Bool {
        guard !query.isEmpty, size > 0, size <= Self.maxBytes else { return false }
        let key = Self.key(url, size: size, date: date)
        lock.lock()
        let cached = texts[key]
        lock.unlock()
        let text: String
        if let cached {
            text = cached
        } else {
            // A picture that can't be read is remembered as having no text, so it isn't tried again.
            text = Self.tidy(read(url) ?? "")
            lock.lock()
            if texts.count >= Self.maxEntries { texts.removeAll() }
            texts[key] = text
            dirty = true
            lock.unlock()
        }
        return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    func save() {
        lock.lock()
        defer { lock.unlock() }
        guard dirty, let file else { return }
        dirty = false
        if let data = try? JSONEncoder().encode(texts) { try? data.write(to: file, options: .atomic) }
    }

    static func tidy(_ text: String) -> String {
        let joined = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return String(joined.prefix(maxText))
    }

    /// Reads the text in one picture with Vision.
    static func recognize(_ url: URL) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(url: url, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: " ")
    }
}
