import Foundation

public struct LedgerEntry: Identifiable, Equatable {
    public let id: String   // file digest
    public let mediaId: String
    public let name: String
    public let at: Date?
    public init(id: String, mediaId: String, name: String, at: Date?) {
        self.id = id
        self.mediaId = mediaId
        self.name = name
        self.at = at
    }
}

/// One Instagram post: a single photo, or every photo of a carousel (its rows share the media id).
/// Display only; the ledger itself stays one row per file, as the CLI expects.
public struct PostRecord: Identifiable, Equatable {
    public let mediaId: String
    public let photoCount: Int
    /// Recorded file names (carousel rows are stored as "carousel" and carry none).
    public let names: [String]
    public let at: Date?
    /// A carousel, even when only some of its rows are left: the ledger is keyed by photo, so a photo posted
    /// again later moves its row to the newer post.
    public let isCarousel: Bool
    public var id: String { mediaId }

    /// Newest post first.
    public static func group(_ entries: [LedgerEntry]) -> [PostRecord] {
        Dictionary(grouping: entries, by: \.mediaId).map { media, rows in
            PostRecord(mediaId: media, photoCount: rows.count,
                       names: rows.map(\.name).filter { !$0.isEmpty && $0 != "carousel" }.sorted(),
                       at: rows.compactMap(\.at).max(),
                       isCarousel: rows.count > 1 || rows.contains { $0.name == "carousel" })
        }.sorted { ($0.at ?? .distantPast, $0.mediaId) > ($1.at ?? .distantPast, $1.mediaId) }
    }
}

/// Ledger of what has been published, by file hash. Same file and format as the Python CLI
/// (~/.img_to_ig/published.json) so both tools skip what the other already posted.
public final class Ledger: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".img_to_ig/published.json")
    }
    static var legacyURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".igpub/published.json")
    }

    /// One-time move of the ledger from the old location. Does nothing if the new file exists
    /// or the old one is missing; the old file is removed only after the copy succeeded.
    public static func migrateLegacy(from old: URL, to new: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: new.path), fm.fileExists(atPath: old.path),
              (try? fm.attributesOfItem(atPath: old.path)[.type] as? FileAttributeType) == .typeRegular else { return }
        let dir = new.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".ledger-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try fm.copyItem(at: old, to: tmp)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            try fm.moveItem(at: tmp, to: new)   // fails if new appeared meanwhile; never overwrites
            try fm.removeItem(at: old)
        } catch {
            try? fm.removeItem(at: tmp)
        }
    }

    private let url: URL
    private var data: [String: Any] = ["published": [String: Any]()]
    /// Set while the file exists but cannot be trusted: publishing and writing stop instead of forgetting past posts.
    private var loadError: Error?
    /// Posted, but not on disk yet because the write failed: still counts as published and goes out with the next write.
    private var unsaved: [String: Any] = [:]
    private let legacy: URL?
    private let lock = NSLock()

    public convenience init(url: URL = Ledger.defaultURL) {
        self.init(url: url, legacy: url == Ledger.defaultURL ? Self.legacyURL : nil)
    }

    init(url: URL, legacy: URL?) {
        self.url = url
        self.legacy = legacy
        if let legacy { Self.migrateLegacy(from: legacy, to: url) }
        reload()
    }

    /// True only when nothing is there: a folder that cannot be opened or a dangling link throws instead.
    private static func isMissing(_ url: URL) throws -> Bool {
        do { _ = try FileManager.default.attributesOfItem(atPath: url.path); return false }
        catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return true }
    }

    private static func read(_ url: URL, legacy: URL?) throws -> [String: Any] {
        do {
            if try isMissing(url) {
                guard let legacy, try !isMissing(legacy) else { return ["published": [String: Any]()] }
                throw IGPubError("舊的已發佈紀錄搬不過來（\(legacy.path)），為避免重複發佈已停止")
            }
            let raw = try Data(contentsOf: url)
            if raw.count <= 5_000_000, let obj = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
               obj["published"] is [String: Any] { return obj }
        } catch let e as IGPubError { throw e } catch {}
        throw IGPubError("已發佈紀錄讀不出來或已損毀（\(url.path)），為避免重複發佈已停止。請還原或移走這個檔案")
    }

    /// Re-reads the file (picks up writes from another instance or the Python CLI). Keeps the last good rows if it fails.
    public func reload() {
        lock.lock(); defer { lock.unlock() }
        do { data = try Self.read(url, legacy: legacy); loadError = nil }
        catch { loadError = error }
    }

    /// Call before publishing anything: throws if past posts cannot be read or a new one could not be recorded.
    public func checkUsable() throws {
        reload()
        lock.lock(); defer { lock.unlock() }
        if let loadError { throw loadError }
        do {
            try makeFolder()
            let probe = url.deletingLastPathComponent().appendingPathComponent(".ledger-\(UUID().uuidString)")
            try Data("x".utf8).write(to: probe)
            try FileManager.default.removeItem(at: probe)
        } catch {
            throw IGPubError("已發佈紀錄寫不進去（\(url.path)），為避免重複發佈已停止：\(error.localizedDescription)")
        }
    }

    /// Newest first; malformed rows are skipped.
    public func entries() -> [LedgerEntry] {
        lock.lock(); defer { lock.unlock() }
        let fmt = ISO8601DateFormatter()
        let fmtFrac = ISO8601DateFormatter()
        fmtFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return published.compactMap { digest, v -> LedgerEntry? in
            guard let row = v as? [String: Any], let media = row["media_id"].map({ "\($0)" }) else { return nil }
            let at = (row["at"] as? String).flatMap { fmt.date(from: $0) ?? fmtFrac.date(from: $0) }
            return LedgerEntry(id: digest, mediaId: media, name: row["file"] as? String ?? "", at: at)
        }.sorted { ($0.at ?? .distantPast, $0.id) > ($1.at ?? .distantPast, $1.id) }
    }

    /// Forgets everything published; keeps other top-level keys and the file format.
    public func clear() throws {
        lock.lock(); defer { lock.unlock() }
        var empty = data
        empty["published"] = [String: Any]()
        try write(empty)
        data = empty
        unsaved = [:]
        loadError = nil
        if let legacy { try? FileManager.default.removeItem(at: legacy) }   // never resurrect old rows
    }

    private var published: [String: Any] {
        (data["published"] as? [String: Any] ?? [:]).merging(unsaved) { _, new in new }
    }

    public func has(_ digest: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return published[digest] != nil
    }

    public func add(digest: String, mediaId: String, name: String) throws {
        lock.lock(); defer { lock.unlock() }
        unsaved[digest] = ["media_id": mediaId, "file": name,
                     "at": ISO8601DateFormatter().string(from: Date())]
        data = try Self.read(url, legacy: legacy)   // keep rows another instance or the CLI added meanwhile
        var next = data
        next["published"] = published
        try write(next)
        data = next
        unsaved = [:]
    }

    private func makeFolder() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func write(_ content: [String: Any]) throws {
        try makeFolder()
        let raw = try JSONSerialization.data(withJSONObject: content, options: [.prettyPrinted, .sortedKeys])
        try raw.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
