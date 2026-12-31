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

    private func photo(_ name: String, _ byte: UInt8 = 0) throws -> URL {
        let u = dir.appendingPathComponent(name)
        try Data([0xFF, 0xD8, 0xFF, 0xE0, byte]).write(to: u)
        return u
    }

    func testSendStepListsThePickedPhotosWhoseCaptionFileWasNotRead() throws {
        let m = try model()
        let photos = try ["a.jpg", "b.jpg", "c.jpg"].enumerated().map { try photo($1, UInt8($0)) }
        for n in ["a.txt", "c.txt"] { try Data([0xA4, 0xE5]).write(to: dir.appendingPathComponent(n)) }
        m.add(urls: photos)
        XCTAssertEqual(m.unreadCaptionPhotos, ["a.jpg", "c.jpg"])
        XCTAssertTrue(m.canGo(.send))            // a notice, not a block
        m.tapItem(m.items[0].id, extend: false)  // unpicked: not going out
        XCTAssertEqual(m.unreadCaptionPhotos, ["c.jpg"])
        m.mode = .carousel                       // never uses the .txt files
        XCTAssertEqual(m.unreadCaptionPhotos, [])
    }

    func testRepairedCaptionFileIsReadWhenThePhotoIsAddedAgain() throws {
        let m = try model(defaultCaption: "dflt")
        let names = ["same", "typed", "emptied", "newphoto", "gone"]
        let photos = try names.enumerated().map { try photo($1 + ".jpg", UInt8($0)) }
        let txt = names.map { dir.appendingPathComponent($0 + ".txt") }
        for t in txt { try Data([0xA4, 0xE5]).write(to: t) }
        m.add(urls: photos)
        m.items[1].caption = "mine"
        m.items[2].caption = ""
        m.add(urls: photos)                      // still unreadable: nothing changes
        XCTAssertEqual(m.items.map(\.unreadCaptionFile), names.map { $0 + ".txt" })
        for t in txt { try Data("text".utf8).write(to: t) }
        try FileManager.default.removeItem(at: txt[4])
        m.busy = true
        m.add(urls: photos)                      // a post that is going out keeps its caption
        XCTAssertEqual(m.items.map(\.caption), ["dflt", "mine", "", "dflt", "dflt"])
        m.busy = false
        _ = try photo("newphoto.jpg", 99)        // exported again under the same name
        m.add(urls: photos)
        XCTAssertEqual(m.items.map(\.caption), ["text", "mine", "", "text", "dflt"])
        XCTAssertEqual(m.items.map(\.unreadCaptionFile), [nil, nil, nil, nil, nil])
        XCTAssertEqual(m.items.map(\.captionFile), ["same.txt", nil, nil, "newphoto.txt", nil])
    }
}
