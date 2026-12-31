import Foundation
import AppKit
import ImageIO
import IGPubCore

struct PhotoItem: Identifiable {
    let id = UUID()
    let url: URL
    var digest: String
    var caption: String
    var alreadyPublished: Bool
    var posted: String?        // the media id the user was shown it with; another one means it was posted since
    var thumbnail: NSImage?
    var bytes: Int = 0
    var captionFile: String?   // name of the sibling .txt the caption came from
    var unreadCaptionFile: String?       // name of a sibling .txt that is there but could not be read
    var options = ItemOptions()          // alt text and tagged people
    var collaboratorsText = ""           // singles only; a carousel has its own
    var aiGenerated = false              // singles only

    /// Width / height of the photo as displayed (thumbnails keep the orientation).
    var aspect: Double {
        guard let s = thumbnail?.size, s.width > 0, s.height > 0 else { return 1 }
        return Double(s.width / s.height)
    }

    var extras: PostExtras? {
        Usernames.parseList(collaboratorsText).map { PostExtras(collaborators: $0, aiGenerated: aiGenerated) }
    }
}

private let stagedKeysDefaultsKey = "stagedKeys"

/// The three pages of publishing, shown in the sidebar.
enum FlowStep: Int, CaseIterable, Identifiable {
    case select, order, edit, send
    var id: Int { rawValue }
    var title: String { ["選擇圖片", "排列順序", "編輯內容", "發佈"][rawValue] }
}

enum UpdateState: Equatable {
    case idle, checking
    case upToDate
    case available(ReleaseInfo)
    case downloading, installing
    case failed(String, ReleaseInfo?)
}

/// One row of the connection test.
struct StepLine: Identifiable {
    let id = UUID()
    let ok: Bool?          // nil = running
    let title: String
    var detail: String?
    var account: String?   // shown monospaced after the detail
    var fix: SetupStep?
}

/// Stages of publishing one photo, as shown by the progress panel's chips.
enum PublishStage: Int, CaseIterable, Comparable {
    case upload, create, wait, publish, cleanup
    var label: String {
        switch self {
        case .upload: return "上傳"
        case .create: return "建立貼文"
        case .wait: return "等待處理"
        case .publish: return "發佈"
        case .cleanup: return "清除暫存"
        }
    }
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

enum ItemProgress: Equatable {
    case pending
    case running(PublishStage)
    case ready      // carousel child uploaded and processed, waiting for the others
    case done
    case failed
    case unconfirmed   // the answer was lost: it may be out
    case notPublished
    var stopped: Bool { self == .failed || self == .unconfirmed }
}

struct ProgressRow: Identifiable {
    let id = UUID()
    let name: String
    var state: ItemProgress = .pending
}

enum PublishMode: String, CaseIterable, Identifiable {
    case singles = "單張"
    case carousel = "多張"
    var id: String { rawValue }
}

@MainActor
final class AppModel: ObservableObject {
    static let tokenLifetimeDays = 60
    static let remindDays = 10
    static let maxPerRunRange = 1...25
    static let maxMB = 8   // Instagram's JPEG limit

    private let secrets: SecretStore
    private let store: ConfigStore
    private let ledger: Ledger
    private let defaults: UserDefaults

    // setup
    @Published var draft: AppConfig { didSet { persistDraft() } }
    @Published var step = 0
    @Published var doneSteps: Set<Int> { didSet { defaults.set(Array(doneSteps), forKey: "doneSteps") } }
    @Published var secretPresent: [String: Bool] = [:]
    @Published var testLines: [StepLine] = []
    @Published var testing = false
    @Published var showSetup: Bool

    // publish
    @Published var config: AppConfig?
    @Published var items: [PhotoItem] = []
    /// Which photos are picked, in pick order (= post order). The grid itself keeps import order.
    @Published var picks = PickOrder<UUID>()
    @Published var mode: PublishMode = .singles
    @Published var flow: FlowStep = .select
    /// Upload state of each selected photo's temporary copy, by content digest (uploaded while editing).
    @Published var stagedState: [String: UploadStager.State] = [:]
    private var stager: UploadStager?
    private var stagerFingerprint = ""
    private var stagingGeneration = 0
    @Published var carouselCaption = ""
    @Published var carouselCollaboratorsText = ""
    @Published var carouselAI = false
    @Published var busy = false
    @Published var log: [String] = []
    @Published var skipped: [String] = []
    @Published var quota: String?
    @Published var errorText: String?
    /// Posts that are out but not in the ledger file yet: lost if the app quits.
    @Published private(set) var unsavedPosts = false
    /// The last core error (carries `fix` / `hint` for the "回到步驟 N 修正" button).
    @Published var lastError: IGPubError?
    @Published var progress: [ProgressRow] = []
    @Published var progressFinished = false
    @Published var history: [LedgerEntry] = []

    // preferences (UserDefaults)
    @Published var showKeychainNotice = false
    private var keychainNoticeContinuation: CheckedContinuation<Void, Never>?
    @Published var updateState: UpdateState = .idle {
        didSet { if UpdatePresentation(updateState, current: currentVersion) == nil { showUpdateSheet = false } }
    }
    /// Set right before the installer quits the old version, so the quit guard lets it through.
    var quittingForUpdate = false
    /// The update window over the main window (opened when a check finds a newer version, or from the notification).
    @Published var showUpdateSheet = false
    /// Photos over the size limit: false = upload the original untouched (best quality; Instagram may refuse it).
    @Published var autoShrink: Bool {
        didSet {
            defaults.set(autoShrink, forKey: "autoShrink")
            Task { await dropStaging() }          // the staged copies were made under the old setting
        }
    }
    /// Collaborators of posts that went out, offered as suggestions in the editor. Only on this Mac.
    @Published var frequentCollaborators: FrequentUsernames {
        didSet { if let d = try? JSONEncoder().encode(frequentCollaborators) { defaults.set(d, forKey: "frequentCollaborators") } }
    }
    @Published var autoCheckUpdates: Bool { didSet { defaults.set(autoCheckUpdates, forKey: "autoCheckUpdates") } }
    @Published var remindExpiry: Bool { didSet { defaults.set(remindExpiry, forKey: "remindExpiry") } }
    @Published var defaultMode: PublishMode { didSet { defaults.set(defaultMode.rawValue, forKey: "defaultMode") } }
    @Published var maxPerRun: Int {
        didSet {
            let c = min(max(maxPerRun, Self.maxPerRunRange.lowerBound), Self.maxPerRunRange.upperBound)
            if c != maxPerRun { maxPerRun = c; return }
            defaults.set(maxPerRun, forKey: "maxPerRun")
        }
    }

    /// Tests pass their own stores: the defaults are the user's real Keychain, settings and record.
    init(secrets: SecretStore = KeychainStore(), store: ConfigStore = ConfigStore(), ledger: Ledger = Ledger(),
         defaults: UserDefaults = .standard) {
        self.secrets = secrets
        self.store = store
        self.ledger = ledger
        self.defaults = defaults
        let saved = store.load()
        config = saved
        carouselCaption = Self.trimmed(saved?.defaultCaption)
        if let d = defaults.data(forKey: "draft"), let dd = try? JSONDecoder().decode(AppConfig.self, from: d) {
            draft = Self.sanitized(dd)
        } else {
            draft = saved ?? AppConfig()
        }
        doneSteps = Set((defaults.array(forKey: "doneSteps") as? [Int]) ?? [])
        remindExpiry = defaults.object(forKey: "remindExpiry") as? Bool ?? true
        autoCheckUpdates = defaults.object(forKey: "autoCheckUpdates") as? Bool ?? true
        frequentCollaborators = defaults.data(forKey: "frequentCollaborators")
            .flatMap { try? JSONDecoder().decode(FrequentUsernames.self, from: $0) }?.sanitized() ?? FrequentUsernames()
        autoShrink = defaults.object(forKey: "autoShrink") as? Bool ?? false
        let dm = defaults.string(forKey: "defaultMode").flatMap(PublishMode.init(rawValue:)) ?? .singles
        defaultMode = dm
        let mpr = defaults.integer(forKey: "maxPerRun")
        maxPerRun = Self.maxPerRunRange.contains(mpr) ? mpr : 10
        mode = dm
        showSetup = true
        refreshSecrets()
        showSetup = !isReady
        UpdateNotifier.shared.onOpen = { [weak self] in self?.openUpdateFromNotification() }
    }

    var isReady: Bool {
        config != nil && SecretNames.all.allSatisfy { secretPresent[$0] == true }
    }

    var tokenAgeDays: Int? {
        guard let d = config?.tokenSavedAt else { return nil }
        return Calendar.current.dateComponents([.day], from: d, to: Date()).day
    }

    /// Days until the token expires: from Instagram's `expires_in` when known, else 60 minus its age.
    var tokenDaysLeft: Int? {
        if let e = config?.tokenExpiresAt {
            return max(0, Int((e.timeIntervalSinceNow / 86_400).rounded(.down)))
        }
        return tokenAgeDays.map { max(0, Self.tokenLifetimeDays - $0) }
    }

    /// Show the expiry warning (only when the user asked to be reminded).
    var tokenWarn: Bool { remindExpiry && (tokenDaysLeft ?? Int.max) <= Self.remindDays }

    /// Instagram refuses to refresh tokens younger than 24 hours.
    var canRefreshToken: Bool {
        config != nil && secretPresent[SecretName.accessToken] == true
            && InstagramClient.canRefresh(savedAt: config?.tokenSavedAt)
    }

    var refreshHelp: String {
        if config == nil || secretPresent[SecretName.accessToken] != true { return "要先完成設定並存入 token" }
        return canRefreshToken ? "向 Instagram 換一個新的 token，有效期重新計算"
                               : "token 存入未滿 24 小時，Instagram 還不允許換發"
    }

    private func persistDraft() {
        if let d = try? JSONEncoder().encode(draft) { defaults.set(d, forKey: "draft") }
    }

    func refreshSecrets() {
        for n in SecretNames.all { secretPresent[n] = secrets.exists(n) }
    }

    // MARK: setup

    private func setError(_ error: Error?) {
        errorText = error?.localizedDescription
        lastError = error as? IGPubError
    }

    /// Opens the wizard at the step that fixes an error.
    func goFix(_ step: SetupStep) {
        self.step = step.rawValue
        errorText = nil
        lastError = nil
        showSetup = true
    }

    /// True when the API host is whitelisted and the version is empty or vNN.N (the token is only sent there).
    static func apiTargetValid(_ c: AppConfig) -> Bool {
        AppConfig.apiHosts.contains(c.apiHost) && (c.apiVersion.isEmpty || c.apiVersion.wholeMatch(of: #/v\d{1,2}\.\d/#) != nil)
    }

    /// A draft read back from UserDefaults is untrusted: reset the API target if it was tampered with.
    static func sanitized(_ d: AppConfig) -> AppConfig {
        guard !apiTargetValid(d) else { return d }
        var c = d
        let def = AppConfig()
        c.apiHost = def.apiHost
        c.apiVersion = def.apiVersion
        return c
    }

    /// Inline validation for one field, using the core's own rules: every other field is set to a known-valid
    /// value, so an error that names `fix` can only come from the field under test.
    static func fieldError(_ fix: SetupStep, _ apply: (inout AppConfig) -> Void) -> String? {
        var c = AppConfig()
        c.userId = "17841400000000000"
        c.endpoint = "https://example.r2.cloudflarestorage.com"
        c.bucket = "my-igpub-bucket"
        apply(&c)
        do {
            try c.validate()
            return nil
        } catch let e as IGPubError {
            return e.fix == fix ? e.message : nil
        } catch {
            return error.localizedDescription
        }
    }

    func saveSecret(_ name: String, _ value: String) {
        do {
            try secrets.set(name, value)
            if name == SecretName.accessToken {
                let now = Date()
                draft.tokenSavedAt = now
                draft.tokenExpiresAt = nil
                if var c = config {
                    c.tokenSavedAt = now
                    c.tokenExpiresAt = nil
                    try store.save(c)
                    config = c
                }
            }
            setError(nil)
        } catch {
            setError(error)
        }
        refreshSecrets()
    }

    func removeSecret(_ name: String) {
        secrets.delete(name)
        refreshSecrets()
    }

    func runTest() async {
        await prepareKeychainAccess()
        guard !testing else { return }
        testing = true
        testLines = []
        lastError = nil
        defer { testing = false }
        func pass(_ title: String, _ detail: String? = nil, account: String? = nil) {
            testLines.append(StepLine(ok: true, title: title, detail: detail, account: account))
        }
        func fail(_ title: String, _ error: Error? = nil, fix: SetupStep? = nil) {
            let e = error as? IGPubError
            lastError = e
            testLines.append(StepLine(ok: false, title: title, detail: e?.hint, fix: e?.fix ?? fix))
        }
        guard let token = secrets.get(SecretName.accessToken) else {
            fail("尚未存入 Instagram token", fix: .meta); return
        }
        guard let ak = secrets.get(SecretName.s3AccessKey), let sk = secrets.get(SecretName.s3SecretKey) else {
            fail("尚未存入儲存空間金鑰", fix: .storage); return
        }
        guard Self.apiTargetValid(draft) else {
            fail("API 主機或版本設定不合法，已停止測試", fix: .meta); return
        }
        let http = URLSessionHTTP()
        do {
            // user_id from /me is the id the publishing endpoints need; fill it in instead of asking the user.
            let me = try await InstagramClient(config: draft, token: token, http: http).me()
            draft.userId = me.userId
            draft.username = me.username
            pass("Instagram 帳號", "已連上", account: "@\(me.username ?? "?") · \(me.userId)")
        } catch {
            fail("Instagram：\(error.localizedDescription)", error)
            return
        }
        do {
            try draft.validate()
            pass("設定格式", "所有欄位都正確")
        } catch {
            fail("設定格式：\(error.localizedDescription)", error)
            return
        }
        let cfg = draft
        do {
            try await TempStorage(config: draft, accessKey: ak, secretKey: sk, http: http).selfTest()
            pass("儲存空間", "上傳、讀回、刪除測試檔成功")
        } catch {
            fail("儲存空間：\(error.localizedDescription)", error)
            return
        }
        do {
            try store.save(cfg)
            config = cfg
            pass("設定已儲存", "可以開始發佈")
        } catch {
            fail(error.localizedDescription, error)
        }
    }

    func finishSetup() {
        showSetup = false
        Task { await refreshQuota() }
    }

    // MARK: publish

    func refreshQuota() async {
        guard !Self.smokeTest else { return }
        await prepareKeychainAccess()
        guard let cfg = config, let token = secrets.get(SecretName.accessToken) else { return }
        let ig = InstagramClient(config: cfg, token: token, http: URLSessionHTTP())
        guard let r = try? await ig.publishingLimit(), let first = (r["data"] as? [[String: Any]])?.first else {
            quota = nil
            return
        }
        let used = first["quota_usage"].map { "\($0)" } ?? "?"
        let total = ((first["config"] as? [String: Any])?["quota_total"]).map { "\($0)" } ?? "?"
        quota = "24 小時內已發佈 \(used) / \(total)"
    }

    func add(urls: [URL]) {
        guard let cfg = config else { return }
        if progressFinished { clearProgress() }   // photos dropped onto a finished run start the next one
        let (ok, bad) = Files.collect(urls, maxBytes: max(cfg.maxBytes, AppConfig.maxSourceBytes))
        skipped = bad.map { "\($0.0.lastPathComponent)：\($0.1)" }
        for u in ok {
            guard let digest = try? Files.sha256(u) else { continue }
            let posted = ledger.mediaIds(for: [digest])[digest], done = posted != nil
            let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            switch Files.addAction(url: u, digest: digest, listed: items.map { ($0.url, $0.digest) }) {
            case .alreadyListed:
                if let i = items.firstIndex(where: { $0.url == u }) { retryCaptionFile(i) }
                continue
            case .sameContent(let i):
                skipped.append("\(u.lastPathComponent)：和已加入的 \(items[i].url.lastPathComponent) 是同一張照片")
                continue
            case .changed where busy:
                skipped.append("\(u.lastPathComponent)：正在發佈，請等發佈完成再加入新的版本")
                continue
            case .changed(let i):      // exported again under the same name: take the new photo, keep what was typed
                let now = Files.replaced(published: items[i].alreadyPublished, picked: isPicked(items[i].id), inLedger: done)
                items[i].digest = digest
                items[i].thumbnail = Self.thumbnail(u)
                items[i].bytes = size
                items[i].alreadyPublished = now.published
                items[i].posted = posted ?? items[i].posted
                if !now.picked { picks.remove([items[i].id]) }
                retryCaptionFile(i)
                continue
            case .add: break
            }
            let txt = u.deletingPathExtension().appendingPathExtension("txt").lastPathComponent
            var cap = Self.trimmed(cfg.defaultCaption), fromFile: String?, unread: String?
            switch Files.captionFile(for: u) {
            case .none: break
            case .text(let t): cap = t; fromFile = t.isEmpty ? nil : txt
            case .unreadable: unread = txt
            }
            let item = PhotoItem(url: u, digest: digest, caption: cap,
                                 alreadyPublished: done, posted: posted, thumbnail: Self.thumbnail(u), bytes: size,
                                 captionFile: fromFile, unreadCaptionFile: unread)
            items.append(item)
            if !done { picks.add([item.id]) }
        }
    }

    /// A photo added again after its unreadable .txt was repaired: takes the text, unless the caption was changed by hand.
    private func retryCaptionFile(_ i: Int) {
        guard !busy, let txt = items[i].unreadCaptionFile else { return }
        let found = Files.captionFile(for: items[i].url)
        if found == .unreadable { return }
        items[i].unreadCaptionFile = nil
        guard case .text(let t) = found, items[i].caption == Self.trimmed(config?.defaultCaption) else { return }
        items[i].caption = t
        items[i].captionFile = t.isEmpty ? nil : txt
    }

    /// Photos going out with a caption that is not the one in their .txt, because it could not be read.
    /// A carousel never uses the .txt files.
    var unreadCaptionPhotos: [String] {
        mode == .carousel ? [] : chosen.filter { $0.unreadCaptionFile != nil }.map(\.url.lastPathComponent)
    }

    nonisolated static func thumbnail(_ url: URL, maxPixel: Int = 240) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }

    private var lastTapped: UUID?

    /// Click toggles one photo; Shift-click picks every photo between the last click and this one, in screen order.
    func tapItem(_ id: UUID, extend: Bool) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if extend, let last = lastTapped, let j = items.firstIndex(where: { $0.id == last }) {
            picks.add(items[min(i, j)...max(i, j)].map(\.id))
        } else {
            picks.toggle(id)
        }
        lastTapped = id
    }

    func isPicked(_ id: UUID) -> Bool { picks.contains(id) }

    func unpickAll() {
        picks.removeAll()
        lastTapped = nil
    }

    /// Adjusts the post order in the order step (negative = earlier).
    func movePick(_ id: UUID, by offset: Int) { picks.move(id, by: offset) }
    func movePick(_ id: UUID, before target: UUID?) { picks.move(id, before: target) }

    /// The picked photos in post order.
    var chosen: [PhotoItem] { picks.ordered(items) }

    var publishProblem: String? {
        let n = chosen.count
        if n == 0 { return "請至少勾選一張照片" }
        if mode == .carousel, !(2...10).contains(n) { return "Instagram API 限制：一則多張貼文只能放 2～10 張，目前勾選 \(n) 張" }
        if mode == .singles, n > maxPerRun { return "單次最多 \(maxPerRun) 則，目前勾選 \(n) 張" }
        if mode == .carousel, carouselCaption.count > AppConfig.maxCaption { return "文案超過 2200 字" }
        if mode == .singles, chosen.contains(where: { $0.caption.count > AppConfig.maxCaption }) {
            return "有文案超過 2200 字"
        }
        for p in chosen {
            do { try p.options.validate() } catch { return "\(p.url.lastPathComponent)：\(error.localizedDescription)" }
        }
        if mode == .carousel {
            guard let c = Usernames.parseList(carouselCollaboratorsText) else { return "合作夥伴的帳號格式不對" }
            do { try PostExtras(collaborators: c).validate() } catch { return error.localizedDescription }
        } else {
            for p in chosen {
                guard let e = p.extras else { return "\(p.url.lastPathComponent)：合作夥伴的帳號格式不對" }
                do { try e.validate() } catch { return "\(p.url.lastPathComponent)：\(error.localizedDescription)" }
            }
        }
        return nil
    }

    /// Marks and unticks photos posted since they were added or last posted from here. Returns how many it unticked.
    private func markPublished() -> Int {
        let new = ledger.newlyPosted(items.map { ($0.digest, $0.posted) })
        let unticked = new.filter { isPicked(items[$0].id) }.count
        for i in new {
            items[i].alreadyPublished = true
            items[i].posted = ledger.mediaIds(for: [items[i].digest])[items[i].digest]
            picks.remove([items[i].id])
        }
        return unticked
    }

    func publish() async {
        guard !isUpdating else { return }      // the update quits the app; never start a publish it could cut short
        await prepareKeychainAccess()
        guard !busy, !isUpdating, publishProblem == nil, let cfg = config,
              let token = secrets.get(SecretName.accessToken),
              let ak = secrets.get(SecretName.s3AccessKey), let sk = secrets.get(SecretName.s3SecretKey) else { return }
        setError(nil)
        busy = true
        defer { busy = false }
        // Taken before the wait below, checked after it: photos dropped in meanwhile were never confirmed.
        let picked = chosen
        let stager = await validStager()
        do { try ledger.checkUsable() } catch { setError(error); return }
        // Posted since the photo was added (by the CLI, or the ledger was unreadable then): let the user decide again.
        let repeats = markPublished()
        if repeats > 0 {
            errorText = "有 \(repeats) 張已經在發佈紀錄裡，已自動取消勾選。確認後再按一次發佈。"
            return
        }
        log = []
        let http = URLSessionHTTP()
        let pub = Publisher(ig: InstagramClient(config: cfg, token: token, http: http),
                            storage: TempStorage(config: cfg, accessKey: ak, secretKey: sk, http: http),
                            ledger: ledger, shrinkOversize: autoShrink, stager: stager)
        let before = ledger.mediaIds(for: picked.map(\.digest))
        let carousel = mode == .carousel
        progress = picked.map { ProgressRow(name: $0.url.lastPathComponent) }
        progressFinished = false
        // The publisher's log callback may run off the main actor; an AsyncStream keeps the lines in order.
        let (stream, cont) = AsyncStream<String>.makeStream()
        let consumer = Task { @MainActor in
            var lines: [String] = []
            for await line in stream {
                lines.append(line)
                self.track(line, carousel: carousel)
            }
            return lines
        }
        let sink: (String) -> Void = { cont.yield($0) }
        var failure: Error?
        do {
            let pubItems = picked.map {
                PublishItem(url: $0.url, digest: $0.digest, caption: $0.caption.trimmingCharacters(in: .whitespacesAndNewlines),
                            options: $0.options, extras: carousel ? PostExtras() : ($0.extras ?? PostExtras()))
            }
            if carousel {
                let extras = PostExtras(collaborators: Usernames.parseList(carouselCollaboratorsText) ?? [], aiGenerated: carouselAI)
                _ = try await pub.publishCarousel(pubItems, caption: carouselCaption.trimmingCharacters(in: .whitespacesAndNewlines),
                                                  extras: extras, log: sink)
            } else {
                _ = try await pub.publishSingles(pubItems, log: sink)
            }
        } catch {
            failure = error
        }
        cont.finish()
        log = await consumer.value
        if let failure {
            let after = ledger.mediaIds(for: picked.map(\.digest))
            let unconfirmed = Set(after.filter { $0.value != before[$0.key] && $0.value.hasPrefix(Ledger.unconfirmedPrefix) }.keys)
            for i in progress.indices {
                switch progress[i].state {
                case .running, .ready: progress[i].state = unconfirmed.contains(picked[i].digest) ? .unconfirmed : .failed
                case .pending: progress[i].state = .notPublished
                default: break
                }
            }
            setError(failure)
            // Singles: photos that already went out must not be posted again by pressing Publish once more.
            // Compared by post, not by "already published": a photo posted again on purpose must be unticked too.
            let sent = picked.filter { after[$0.digest] != before[$0.digest] }
            for i in items.indices where sent.contains(where: { $0.id == items[i].id }) {
                items[i].alreadyPublished = true
                items[i].posted = after[items[i].digest]
            }
            picks.remove(Set(sent.map(\.id)))
            let out = sent.count - unconfirmed.count
            if out > 0 {
                errorText = (errorText ?? "") + "\n已有 \(out) 張成功發佈，已自動取消勾選，再按發佈不會重複發這幾張。"
            }
        } else {
            for i in progress.indices { progress[i].state = .done }
            frequentCollaborators.record(carousel ? (Usernames.parseList(carouselCollaboratorsText) ?? [])
                                                  : picked.flatMap { $0.extras?.collaborators ?? [] })
            let digests = Set(picked.map { $0.digest })
            picks.remove(Set(items.filter { digests.contains($0.digest) }.map(\.id)))
            items.removeAll { digests.contains($0.digest) }
            for d in digests { stagedState[d] = nil }
            // The next post starts fresh: a multi-photo post's text (back to the default caption), the last import's
            // skip list and the mode belong to this one.
            carouselCaption = Self.trimmed(config?.defaultCaption)
            carouselCollaboratorsText = ""
            carouselAI = false
            skipped = []
            mode = defaultMode
        }
        unsavedPosts = ledger.hasUnsaved
        if unsavedPosts {
            errorText = (errorText.map { $0 + "\n" } ?? "")
                + "貼文已經發佈，但沒能寫入已發佈紀錄，請不要重複發佈。先不要結束 App；"
                + "排除磁碟空間、權限，或紀錄檔損毀／被移走的問題後，到設定的發佈紀錄按「再寫入一次」。"
        }
        progressFinished = true
        await refreshQuota()
    }

    /// Maps the publisher's log lines onto per-photo progress. Each "上傳 …" line starts the next photo.
    private func track(_ line: String, carousel: Bool) {
        if carousel {
            // Photos are prepared a few at a time, so rows are matched by file name rather than by order.
            func row(_ name: String, _ state: ItemProgress) {
                if let i = progress.firstIndex(where: { $0.name == name && $0.state != .done }) { progress[i].state = state }
            }
            if line.hasPrefix("上傳 "), line.hasSuffix("…") { row(String(line.dropFirst(3).dropLast()), .running(.upload)) }
            else if line.hasPrefix("就緒 ") { row(String(line.dropFirst(3)), .ready) }
            else if line.hasPrefix("已發佈") { for i in progress.indices { progress[i].state = .done } }
            return
        }
        let current = progress.firstIndex { if case .running = $0.state { return true }; return false }
        if line.hasPrefix("上傳") {
            if let c = current { progress[c].state = .done }
            if let next = progress.firstIndex(where: { $0.state == .pending }) { progress[next].state = .running(.upload) }
        } else if line.hasPrefix("等待"), let c = current {
            progress[c].state = .running(.wait)
        } else if line.hasPrefix("已發佈"), let c = current {
            progress[c].state = .done
        }
    }

    func clearProgress() {
        progress = []
        progressFinished = false
    }

    func refreshToken() async {
        await prepareKeychainAccess()
        guard canRefreshToken, let cfg = config, let token = secrets.get(SecretName.accessToken) else { return }
        do {
            let new = try await InstagramClient(config: cfg, token: token, http: URLSessionHTTP()).refreshToken()
            try secrets.set(SecretName.accessToken, new.token)
            let now = Date()
            var c = cfg
            c.tokenSavedAt = now
            c.tokenExpiresAt = new.expiresIn.map { now.addingTimeInterval(TimeInterval($0)) }
            try store.save(c)
            config = c
            draft.tokenSavedAt = c.tokenSavedAt
            draft.tokenExpiresAt = c.tokenExpiresAt
            log = ["已換發 token，有效期重新計算"]
            setError(nil)
        } catch {
            setError(error)
        }
    }

    // MARK: settings

    /// Saves publishing defaults (validated by ConfigStore).
    func saveConfig(_ c: AppConfig) -> String? {
        do {
            let old = config?.defaultCaption
            try store.save(c)
            config = c
            applyDefaultCaption(from: old, to: c.defaultCaption)
            draft.defaultCaption = c.defaultCaption
            draft.maxBytes = c.maxBytes
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// A new default caption reaches every caption still showing the old one (or nothing); edited text and
    /// captions from a .txt file stay as they are.
    private func applyDefaultCaption(from old: String?, to new: String) {
        let was = Self.trimmed(old), now = Self.trimmed(new)
        guard was != now else { return }
        for i in items.indices where items[i].captionFile == nil && (items[i].caption == was || items[i].caption.isEmpty) {
            items[i].caption = now
        }
        if carouselCaption == was || carouselCaption.isEmpty { carouselCaption = now }
    }

    private static func trimmed(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    func reloadHistory() {
        ledger.reload()                      // also retries posts that could not be written
        unsavedPosts = ledger.hasUnsaved
        history = ledger.entries()
    }

    /// Why something has to wait for the post that is going out; nil when it may go ahead.
    func refusal(_ rule: BusyRule) -> String? { rule.refusal(publishing: busy) }

    func clearHistory() -> String? {
        if let why = refusal(.clearHistory) { return why }
        do {
            try ledger.clear()
            reloadHistory()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Deletes Keychain items, config.json and app preferences (and optionally the shared ledger), then returns to
    /// the wizard. Returns an error message if something could not be removed.
    func removeAllData(clearLedger: Bool) -> String? {
        if let why = refusal(.removeAllData) { return why }
        Task { await dropStaging() }          // best effort: delete the temporary copies while the keys are still in memory
        var problems: [String] = []
        var stillThere: [String] = []
        for n in SecretNames.all where !secrets.delete(n) && secrets.get(n) != nil { stillThere.append(n) }
        do { try store.delete() } catch { problems.append("設定檔：\(error.localizedDescription)") }
        if clearLedger, let e = clearHistory() { problems.append("發佈紀錄：\(e)") }
        config = nil
        draft = AppConfig()
        doneSteps = []
        step = 0
        items = []
        picks.removeAll()
        testLines = []
        quota = nil
        clearProgress()
        for k in ["draft", "doneSteps", IconStyle.key, "remindExpiry", "defaultMode", "maxPerRun", "autoCheckUpdates", "lastUpdateCheck", "keychainNoticeSeen", "autoShrink", "frequentCollaborators"] {
            defaults.removeObject(forKey: k)
        }
        remindExpiry = true
        defaultMode = .singles
        mode = .singles
        refreshSecrets()
        for n in SecretNames.all where secretPresent[n] == true && !stillThere.contains(n) { stillThere.append(n) }
        if !stillThere.isEmpty { problems.append("鑰匙圈項目沒有刪除成功：\(stillThere.joined(separator: "、"))") }
        setError(nil)
        showSetup = true
        return problems.isEmpty ? nil : problems.joined(separator: "\n")
    }

    // MARK: flow + staging

    func canGo(_ s: FlowStep) -> Bool {
        guard refusal(.changeStep) == nil else { return false }
        switch s {
        case .select: return true
        case .order, .edit: return !chosen.isEmpty
        case .send: return !chosen.isEmpty && publishProblem == nil
        }
    }

    func go(_ s: FlowStep) {
        guard canGo(s) else { return }
        // A finished run's result (progress and error) belongs to that run; leaving step 3 drops it.
        if progressFinished && s != flow {
            clearProgress()
            setError(nil)
        }
        flow = s
        if s != .select { Task { await syncStaging() } }
    }

    var stagedReady: Int { chosen.filter { stagedState[$0.digest] == .ready }.count }
    var stagedFailed: Int { chosen.filter { if case .failed = stagedState[$0.digest] { return true }; return false }.count }

    func clearItems() {
        let digests = Set(items.map(\.digest))
        items = []
        picks.removeAll()
        Task { await discardStaged(digests) }
    }


    /// Objects of a previous session that never got used (the app quit in between) are deleted first.
    /// Only keys of the exact shape this app creates are touched, whatever is stored.
    private func removeLeftovers(_ storage: TempStorage, config: AppConfig) async {
        let old = defaults.stringArray(forKey: stagedKeysDefaultsKey) ?? []
        defaults.removeObject(forKey: stagedKeysDefaultsKey)
        for k in old where StagingKeys.isOwn(k, prefix: config.prefix) { await storage.delete(k) }
    }

    /// Identifies the storage the staged copies live in; any change (bucket, endpoint, prefix, keys, size limit) invalidates them.
    private func fingerprint(_ cfg: AppConfig, _ ak: String) -> String {
        [cfg.endpoint, cfg.bucket, cfg.prefix, cfg.region, String(cfg.maxBytes), ak].joined(separator: "\u{1}")
    }

    /// The stager, only if it still matches the current storage settings (otherwise it is dropped).
    private func validStager() async -> UploadStager? {
        guard let s = stager else { return nil }
        guard let cfg = config, let ak = secrets.get(SecretName.s3AccessKey), fingerprint(cfg, ak) == stagerFingerprint else {
            await dropStaging(); return nil
        }
        return s
    }

    private func makeStager() async -> UploadStager? {
        if let s = await validStager() { return s }
        guard !Self.smokeTest, let cfg = config,
              let ak = secrets.get(SecretName.s3AccessKey), let sk = secrets.get(SecretName.s3SecretKey) else { return nil }
        let storage = TempStorage(config: cfg, accessKey: ak, secretKey: sk, http: URLSessionHTTP())
        await removeLeftovers(storage, config: cfg)
        let shrink = autoShrink, limit = cfg.maxBytes
        nonisolated(unsafe) let d = defaults        // UserDefaults is thread-safe
        let s = UploadStager(storage: storage,
                             prepare: { try Publisher.prepareBytes($0, maxBytes: limit, shrinkOversize: shrink) },
                             onChange: { keys in d.set(keys, forKey: stagedKeysDefaultsKey) })
        stager = s
        stagerFingerprint = fingerprint(cfg, ak)
        return s
    }

    /// Uploads the selected photos (a few at a time) and removes copies of photos that are no longer selected.
    func syncStaging() async {
        guard !isUpdating else { return }
        await prepareKeychainAccess()
        guard !isUpdating, let s = await makeStager() else { return }
        if isUpdating { await dropStaging(); return }   // the update started while the stager was being made
        stagingGeneration += 1
        let generation = stagingGeneration
        let items = chosen.map { PublishItem(url: $0.url, digest: $0.digest, caption: "") }
        let want = Set(items.map(\.digest))
        await discardStaged(await s.staged.subtracting(want))
        for it in items where stagedState[it.digest] != .ready { stagedState[it.digest] = .uploading }
        await withTaskGroup(of: Void.self) { group in
            var started = 0
            func next() {
                guard started < items.count else { return }
                let it = items[started]; started += 1
                group.addTask {
                    await s.stage(it)
                    let st = await s.state(of: it.digest)
                    await MainActor.run { if let st { self.stagedState[it.digest] = st } }
                }
            }
            for _ in 0..<min(Publisher.parallelPhotos, items.count) { next() }
            while await group.next() != nil {
                if generation != self.stagingGeneration { group.cancelAll(); continue }   // drain, start nothing new
                next()
            }
        }
    }

    private func discardStaged(_ digests: Set<String>) async {
        guard !digests.isEmpty else { return }
        for d in digests { stagedState[d] = nil }
        await stager?.discard(digests)
    }

    private func dropStaging() async {
        stagingGeneration += 1
        let old = stager                    // detach first, so nobody picks up the closing stager meanwhile
        stager = nil
        stagerFingerprint = ""
        await old?.discardAll()
        stagedState = [:]
    }

    // MARK: keychain notice

    /// Before the first read of the stored secrets, tell the user which Keychain item macOS is about to ask about.
    /// Shown once (and from Settings any time); the system prompts follow right after.
    /// Set by scripts/verify.sh so the launch test never touches the Keychain or the network.
    static let smokeTest = ProcessInfo.processInfo.environment["IMG_TO_IG_SMOKE_TEST"] == "1"

    func prepareKeychainAccess() async {
        guard !Self.smokeTest else { return }
        guard !defaults.bool(forKey: "keychainNoticeSeen"),
              SecretNames.all.contains(where: { secretPresent[$0] == true }) else { return }
        showKeychainNotice = true
        await withCheckedContinuation { keychainNoticeContinuation = $0 }
    }

    func acknowledgeKeychainNotice() {
        defaults.set(true, forKey: "keychainNoticeSeen")
        showKeychainNotice = false
        keychainNoticeContinuation?.resume()
        keychainNoticeContinuation = nil
    }

    // MARK: updates

    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0" }

    /// Checks at most once a day, and only when the user left automatic checks on.
    func autoCheckIfDue() async {
        guard !Self.smokeTest else { return }
        guard autoCheckUpdates, updateState == .idle else { return }
        let last = defaults.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 24 * 3600 else { return }
        await checkForUpdates(manual: false)
    }

    /// The result shows in the update window (a menu check also reports "up to date" or a failure there).
    /// `showSheet: false` from Settings, which shows the result itself: the window would open behind it.
    func checkForUpdates(manual: Bool, showSheet: Bool = true) async {
        switch updateState { case .checking, .downloading, .installing: return; default: break }
        updateState = .checking
        defaults.set(Date(), forKey: "lastUpdateCheck")
        do {
            if let r = try await UpdateChecker(http: URLSessionHTTP()).newerRelease(than: currentVersion) {
                updateState = .available(r)
                if showSheet { showUpdateSheet = true }
                if !manual { await UpdateNotifier.shared.postIfInactive(version: r.version, current: currentVersion) }
            } else {
                UpdateNotifier.shared.clear()
                updateState = manual ? .upToDate : .idle
                if manual && showSheet { showUpdateSheet = true }
            }
        } catch {
            updateState = manual ? .failed(error.localizedDescription, nil) : .idle   // a silent check never nags
            if manual && showSheet { showUpdateSheet = true }
        }
    }

    /// Downloading or installing an update: publishing and staging are refused until the app restarts.
    var isUpdating: Bool {
        switch updateState { case .downloading, .installing: return true; default: return false }
    }

    /// Clicking the notification: open the update window, or re-check when this launch has nothing to show
    /// (the app was relaunched, or the update was dismissed meanwhile).
    func openUpdateFromNotification() {
        switch updateState {
        case .available, .downloading, .installing:
            showUpdateSheet = true
        case .failed(_, let r) where r != nil:
            showUpdateSheet = true
        default:
            Task { await checkForUpdates(manual: true) }
        }
    }

    /// 稍後 / 關閉 anywhere: hide the update window and drop the notification.
    func dismissUpdate() {
        updateState = .idle
        UpdateNotifier.shared.clear()
    }

    /// From an available release, or a retry after a failed attempt.
    func installUpdate() async {
        let release: ReleaseInfo
        switch updateState {
        case .available(let r): release = r
        case .failed(_, let r?): release = r
        default: return
        }
        guard refusal(.installUpdate) == nil else { return }
        reloadHistory()
        guard !unsavedPosts else {
            updateState = .failed("有貼文還沒寫入已發佈紀錄，更新會讓這筆紀錄遺失。請先到設定的發佈紀錄按「再寫入一次」。", release); return
        }
        let running = Bundle.main.bundleURL
        guard running.pathExtension == "app" else {
            updateState = .failed("只有打包好的 App 能自動更新", nil); return
        }
        let current = currentVersion
        updateState = .downloading
        // Finish or cancel background staging first: the update quits this instance, and an upload still in
        // flight would leave an object in the user's bucket while the new instance starts its own cleanup.
        await dropStaging()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("img_to_ig-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let zip = try await UpdateDownloader.download(release, into: work)
            updateState = .installing
            try await Task.detached(priority: .userInitiated) {
                try UpdateInstaller.checkDigest(zip, expected: release.sha256)
                let app = try UpdateInstaller.unpack(zip, into: work)
                try UpdateInstaller.verifyCandidate(app, running: running, expectedVersion: release.version, currentVersion: current)
                try UpdateInstaller.install(app, over: running, expectedVersion: release.version, currentVersion: current)
            }.value
        } catch {
            updateState = .failed(error.localizedDescription, release)
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: running, configuration: cfg) { _, error in
            DispatchQueue.main.async {
                if error == nil {
                    // An open sheet keeps NSApp.terminate from quitting, which would leave the old version running:
                    // let SwiftUI close it first, then quit.
                    self.showUpdateSheet = false
                    self.quittingForUpdate = true
                    UpdateNotifier.shared.clear()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { exit(0) }   // already installed; never linger
                } else { self.updateState = .failed("已更新到 \(release.version)，但自動重新開啟失敗，請手動重新開啟 img_to_ig", nil) }
            }
        }
    }

    /// Plain-text diagnostics. Never includes tokens, keys, the endpoint or bucket.
    func diagnostics() -> String {
        let info = Bundle.main.infoDictionary
        var lines = ["img_to_ig 診斷資訊",
                     "產生時間：\(ISO8601DateFormatter().string(from: Date()))",
                     "App 版本：\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))",
                     "macOS：\(ProcessInfo.processInfo.operatingSystemVersionString)"]
        if let c = config {
            lines.append("已儲存設定：有")
            lines.append("設定檢查：" + ((try? c.validate()) != nil ? "通過" : "未通過"))
            lines.append("API 主機：\(c.apiHost)")
            lines.append("API 版本：\(c.apiVersion.isEmpty ? "（未指定）" : c.apiVersion)")
            lines.append("檔案大小上限：\(c.maxBytes / 1024 / 1024) MB")
            lines.append("token 已使用天數：\(tokenAgeDays.map(String.init) ?? "未知")")
            lines.append("token 剩餘天數：\(tokenDaysLeft.map(String.init) ?? "未知")")
        } else {
            lines.append("已儲存設定：無")
            var e = "通過"
            do { try draft.validate() } catch { e = "未通過：\(error.localizedDescription)" }
            lines.append("草稿設定檢查：\(e)")
        }
        for n in SecretNames.all { lines.append("鑰匙圈 \(n)：\(secretPresent[n] == true ? "有" : "無")") }
        lines.append("最近的錯誤：\(scrub(lastError?.message ?? errorText ?? "無", config ?? draft))")
        return lines.joined(separator: "\n") + "\n"
    }

}

enum SecretNames {
    static let all = [SecretName.accessToken, SecretName.s3AccessKey, SecretName.s3SecretKey]
}
