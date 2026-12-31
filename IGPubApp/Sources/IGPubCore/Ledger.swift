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
    /// The media id, or what is known about a post Instagram gave no id for.
    public var label: String {
        if mediaId.hasPrefix(Ledger.unconfirmedPrefix) { return "未確認是否發出" }
        if mediaId.hasPrefix(Ledger.publishedPrefix) { return "已發佈，沒有編號" }
        return mediaId
    }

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
    /// Stand-ins for the media id, followed by the container id. Same text in igpub.
    public static let unconfirmedPrefix = "unconfirmed:"   // the post may or may not be out
    public static let publishedPrefix = "published:"       // it is out, but the answer with its id was lost

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".img_to_ig/published.json")
    }
    static var legacyURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".igpub/published.json")
    }

    /// One-time move of the ledger from the old location. Does nothing if the new file exists
    /// or the old one is missing; the old file is removed only once the new one is safely on disk.
    static func migrateLegacy(from old: URL, to new: URL, sync: (Int32) throws -> Void = Ledger.syncToDisk) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: new.path), fm.fileExists(atPath: old.path),
              (try? fm.attributesOfItem(atPath: old.path)[.type] as? FileAttributeType) == .typeRegular else { return }
        let dir = new.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            // moveItem fails if new appeared meanwhile; never overwrites
            if try writeSynced(Data(contentsOf: old), to: new, sync: sync, place: fm.moveItem) { try fm.removeItem(at: old) }
        } catch {}   // the old file is still there: `read` stops publishing while the new one is missing
    }

    private let url: URL
    private var data: [String: Any] = ["published": [String: Any]()]
    /// Set while the file exists but cannot be trusted: publishing and writing stop instead of forgetting past posts.
    private var loadError: Error?
    /// Posted, but not on disk yet because the write failed: still counts as published and goes out with the next write.
    private var unsaved: [String: Any] = [:]
    private let legacy: URL?
    private let lock = NSLock()
    var sync: (Int32) throws -> Void = Ledger.syncToDisk   // replaced in tests

    public convenience init(url: URL = Ledger.defaultURL) {
        self.init(url: url, legacy: url == Ledger.defaultURL ? Self.legacyURL : nil)
    }

    init(url: URL, legacy: URL?) {
        self.url = url
        self.legacy = legacy
        if let legacy { Self.migrateLegacy(from: legacy, to: url) }
        reload()
    }

    /// True only when nothing is there: a folder that cannot be opened, or a dangling link anywhere in the path
    /// (a moved folder, an unmounted drive), is not a first run.
    private static func isMissing(_ url: URL) throws -> Bool {
        let fm = FileManager.default
        do { _ = try fm.attributesOfItem(atPath: url.path); return false }
        catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            var folder = url.deletingLastPathComponent()
            while folder.path != "/" {
                if (try? fm.destinationOfSymbolicLink(atPath: folder.path)) != nil, !fm.fileExists(atPath: folder.path) {
                    return false
                }
                folder.deleteLastPathComponent()
            }
            return true
        }
    }

    private static func read(_ url: URL, legacy: URL?) throws -> [String: Any] {
        do {
            if try isMissing(url) {
                guard let legacy, try !isMissing(legacy) else { return ["published": [String: Any]()] }
                throw IGPubError("舊的已發佈紀錄搬不過來（\(legacy.path)），為避免重複發佈已停止")
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let raw = try file.read(upToCount: 5_000_001) ?? Data()
            if raw.count <= 5_000_000, let obj = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
               obj["published"] is [String: Any] { return obj }
        } catch let e as IGPubError { throw e } catch {}
        throw IGPubError("已發佈紀錄讀不出來或已損毀（\(url.path)），為避免重複發佈已停止。請還原或移走這個檔案")
    }

    /// Re-reads the file (picks up writes from another instance or the Python CLI) and retries rows that could not be
    /// written earlier. Keeps the last good rows if it fails.
    public func reload() {
        lock.lock(); defer { lock.unlock() }
        do { data = try Self.read(url, legacy: legacy); loadError = nil }
        catch { loadError = error; return }
        if !unsaved.isEmpty { try? flush(wait: 0) }   // still unsaved if it fails: see hasUnsaved
    }

    /// Call before publishing anything: throws if past posts cannot be read or a new one could not be recorded.
    public func checkUsable() throws {
        reload()
        lock.lock(); defer { lock.unlock() }
        if let loadError { throw loadError }
        do {
            if !unsaved.isEmpty { try flush() }
            try withFileLock { target in
                let probe = target.deletingLastPathComponent().appendingPathComponent(".ledger-\(UUID().uuidString)")
                try Data("x".utf8).write(to: probe)
                try FileManager.default.removeItem(at: probe)
            }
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
        try withFileLock { try write(empty, to: $0) }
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

    /// Posts that are out but only remembered in memory: lost if the app quits before a write succeeds.
    public var hasUnsaved: Bool {
        lock.lock(); defer { lock.unlock() }
        return !unsaved.isEmpty
    }

    /// Empty for a damaged row: it still counts as published.
    private static func mediaId(_ row: Any?) -> String? {
        row.map { "\(($0 as? [String: Any])?["media_id"] ?? "")" }
    }

    /// The latest post of each photo; comparing before and after a run shows what went out, re-posts included.
    public func mediaIds(for digests: [String]) -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        let rows = published
        return digests.reduce(into: [:]) { out, d in
            out[d] = Self.mediaId(rows[d])
        }
    }

    /// Which photos got a (new) post since their post id was last looked at.
    public func newlyPosted(_ seen: [(digest: String, posted: String?)]) -> [Int] {
        let now = mediaIds(for: seen.map(\.digest))
        return seen.indices.filter { now[seen[$0].digest] != nil && now[seen[$0].digest] != seen[$0].posted }
    }

    /// Records every photo of one post in a single write, so a carousel is never half recorded.
    public func add(digests: [String], mediaId: String, name: String) throws {
        lock.lock(); defer { lock.unlock() }
        let at = ISO8601DateFormatter().string(from: Date())
        for d in digests { unsaved[d] = ["media_id": mediaId, "file": name, "at": at] }
        try flush()
    }

    /// Call right before the publish request. Records the post as unconfirmed first, so a crash, a lost answer or a full
    /// disk afterwards cannot lead to a second post. Refuses when a photo was recorded by another program since
    /// `expected` (`mediaIds(for:)` when the run began). Returns the rows it replaced, for `unclaim`. Same in igpub/state.py.
    func claim(digests: [String], containerId: String, name: String, expected: [String: String]) throws -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        var old: [String: Any] = [:]
        try withFileLock { target in
            data = try Self.read(url, legacy: legacy)
            var next = data, rows = published
            for d in digests {
                guard Self.mediaId(rows[d]) == expected[d] else {
                    throw IGPubError("這張照片剛剛已由另一個程式發佈，或正在發佈；已停止，沒有重複發出")
                }
                old[d] = rows[d]
            }
            let at = ISO8601DateFormatter().string(from: Date())
            for d in digests { rows[d] = ["media_id": Self.unconfirmedPrefix + containerId, "file": name, "at": at] }
            next["published"] = rows
            try write(next, to: target)
            data = next
        }
        return old
    }

    /// Instagram said no: puts the rows from before `claim` back, except where another program recorded something since.
    func unclaim(digests: [String], containerId: String, old: [String: Any]) throws {
        lock.lock(); defer { lock.unlock() }
        try withFileLock { target in
            var next = try Self.read(url, legacy: legacy)
            var rows = next["published"] as? [String: Any] ?? [:]
            for d in digests where Self.mediaId(rows[d]) == Self.unconfirmedPrefix + containerId {
                rows[d] = old[d]
            }
            next["published"] = rows
            try write(next, to: target)
            data = next
        }
    }

    /// Writes the unsaved rows on top of what is on disk now. Call with `lock` held.
    private func flush(wait: TimeInterval = 2) throws {
        try withFileLock(wait: wait) { target in
            data = try Self.read(url, legacy: legacy)   // keep rows another instance or the CLI added meanwhile
            var next = data
            next["published"] = published
            try write(next, to: target)
            data = next
            unsaved = [:]
        }
    }

    /// Runs `body` while no other app instance or CLI can write. Passes the real file, so a linked ledger stays a link.
    /// The lock is a file next to it (same name in igpub/state.py): the ledger itself is replaced on every write.
    private func withFileLock(wait: TimeInterval = 2, _ body: (URL) throws -> Void) throws {
        let target = url.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(target.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw IGPubError("鎖定檔打不開（\(String(cString: strerror(errno)))）") }
        defer { close(fd) }   // also releases the lock
        let deadline = Date().addingTimeInterval(wait)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                throw IGPubError("另一個程式正在使用已發佈紀錄，或這個磁碟不支援鎖定")
            }
            usleep(20_000)
        }
        try body(target)
    }

    private func write(_ content: [String: Any], to target: URL) throws {
        let raw = try JSONSerialization.data(withJSONObject: content, options: [.prettyPrinted, .sortedKeys])
        _ = try Self.writeSynced(raw, to: target, sync: sync) {
            guard rename($0.path, $1.path) == 0 else { throw Self.posixError() }
        }
    }

    /// Not Data's .atomic: it does not promise that the file, or its new name, survives a power cut. Throws if the file
    /// could not be put in place. False: it is in place, but this disk could not confirm its new name. Same in igpub/state.py.
    private static func writeSynced(_ raw: Data, to target: URL, sync: (Int32) throws -> Void,
                                    place: (URL, URL) throws -> Void) throws -> Bool {
        let folder = target.deletingLastPathComponent()
        let tmp = folder.appendingPathComponent(".ledger-\(UUID().uuidString)")
        let fd = open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: raw)
            try sync(fd)
            try file.close()
            try place(tmp, target)
        } catch {
            unlink(tmp.path)
            throw error
        }
        // The record is in place by now, so a disk that cannot sync folders must not make this look like a failure.
        let dir = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard dir >= 0 else { return false }
        defer { close(dir) }
        do { try sync(dir); return true } catch { return false }
    }

    /// fsync alone may leave the data in the drive's own cache; not every disk supports F_FULLFSYNC. Same in igpub/state.py.
    private static func syncToDisk(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { throw posixError() }
    }

    private static func posixError() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
