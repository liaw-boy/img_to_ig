import XCTest
@testable import IGPubCore
@testable import IGPubApp

/// Everything the model touches is made up and lives in a temporary folder: never call `AppModel()` here, its defaults
/// are the real Keychain, settings and record.
@MainActor
final class AppModelTests: XCTestCase {
    final class Secrets: SecretStore {
        var values: [String: String] = [:]
        func get(_ account: String) -> String? { values[account] }
        func set(_ account: String, _ value: String) throws { values[account] = value }
        func delete(_ account: String) -> Bool { values[account] = nil; return true }
    }

    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("IGPubAppTests-\(UUID().uuidString)")
    private let secrets = Secrets()
    private lazy var ledgerURL = dir.appendingPathComponent("p.json")

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func model(defaultCaption: String = "") throws -> AppModel {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in SecretNames.all { secrets.values[n] = "made-up" }
        try Ledger(url: ledgerURL).add(digests: ["d"], mediaId: "1", name: "a.jpg")
        let store = ConfigStore(url: dir.appendingPathComponent("config.json"))
        var c = AppConfig()
        c.userId = "17841400000000000"
        c.endpoint = "https://acct.r2.cloudflarestorage.com"
        c.bucket = "my-igpub-bucket"
        c.defaultCaption = defaultCaption
        try store.save(c)
        // A suite named by its path is stored there, not in ~/Library/Preferences.
        let defaults = try XCTUnwrap(UserDefaults(suiteName: dir.appendingPathComponent("defaults").path))
        return AppModel(secrets: secrets, store: store, ledger: Ledger(url: ledgerURL), defaults: defaults)
    }

    func testRecordIsNotClearedWhilePublishing() throws {
        let m = try model()
        m.busy = true
        XCTAssertNotNil(m.clearHistory())
        XCTAssertTrue(Ledger(url: ledgerURL).has("d"))
        m.busy = false
        XCTAssertNil(m.clearHistory())
        XCTAssertFalse(Ledger(url: ledgerURL).has("d"))
    }

    func testDataIsNotRemovedWhilePublishing() throws {
        let m = try model()
        m.busy = true
        XCTAssertNotNil(m.removeAllData(clearLedger: false))
        XCTAssertNotNil(m.config)
        XCTAssertEqual(secrets.values.count, SecretNames.all.count)
        m.busy = false
        XCTAssertNil(m.removeAllData(clearLedger: false))
        XCTAssertNil(m.config)
    }

    func testStepDoesNotChangeWhilePublishing() throws {
        let m = try model()
        m.flow = .send
        m.busy = true
        m.go(.select)
        XCTAssertEqual(m.flow, .send)
        m.busy = false
        m.go(.select)
        XCTAssertEqual(m.flow, .select)
    }

    func testUpdateIsNotInstalledWhilePublishing() async throws {
        let m = try model()
        let u = URL(string: "https://example.invalid/x.zip")!
        let offer = UpdateState.available(ReleaseInfo(version: "9.9.9", notes: "", pageURL: u, assetURL: u, assetSize: 1, sha256: ""))
        m.updateState = offer
        m.busy = true
        await m.installUpdate()
        XCTAssertEqual(m.updateState, offer)
        m.busy = false
        await m.installUpdate()                  // stops by itself: the test runner is not a packaged app
        XCTAssertNotEqual(m.updateState, offer)
    }

    func testUnreadableCaptionFileIsShownAndDoesNotStopOtherPhotos() throws {
        let m = try model(defaultCaption: "dflt")
        let photos = try ["a b.jpg", "c.jpg", "d.jpg"].enumerated().map { i, name in
            let u = dir.appendingPathComponent(name)
            try Data([0xFF, 0xD8, 0xFF, 0xE0, UInt8(i)]).write(to: u)
            return u
        }
        try Data([0xA4, 0xE5]).write(to: dir.appendingPathComponent("a b.txt"))   // not UTF-8
        try Data("text".utf8).write(to: dir.appendingPathComponent("c.txt"))
        m.add(urls: photos)
        XCTAssertEqual(m.items.map(\.caption), ["dflt", "text", "dflt"])
        XCTAssertEqual(m.items.map(\.unreadCaptionFile), ["a b.txt", nil, nil])
        XCTAssertEqual(m.items.map(\.captionFile), [nil, "c.txt", nil])
        XCTAssertNil(m.publishProblem)
    }
}
