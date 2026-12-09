import XCTest
@testable import MacMoveCore

/// The exporter over a fixture home folder: the Windows-shaped layout (D3),
/// the manifest with sizes and hashes, and each skip rule.
final class BoxExporterTests: XCTestCase {
    var root: URL!
    var home: URL!
    var box: URL!
    /// The home is on a case-sensitive file system (Linux), so it can hold
    /// both Case.txt and case.txt. APFS on macOS usually cannot.
    var caseSensitive = false

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("boxexporter-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        box = root.appendingPathComponent("box")
        try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        try write("Documents/taxes.txt", "tax-return")
        try write("Documents/Work/plan.md", "the plan")
        try write("Documents/Case.txt", "upper")
        caseSensitive = !FileManager.default.fileExists(atPath: home.appendingPathComponent("Documents/case.txt").path)
        if caseSensitive { try write("Documents/case.txt", "lower") }
        try write("Documents/a:b.txt", "colon")
        try write("Documents/.DS_Store", "finder")
        try write("Movies/clip.mov", "movie")
        try write("Pictures/beach.jpg", "beach-picture")
        try write("Pictures/Photos Library.photoslibrary/originals/1.jpg", "library")
        try write("Music/song.mp3", "song")
        try write("Desktop/note.txt", "desk")
        try write("Library/Application Support/Firefox/profiles.ini",
                  "[Profile0]\nName=default\nIsRelative=1\nPath=Profiles/abc.default-release\n")
        try write("Library/Application Support/Firefox/Profiles/abc.default-release/places.sqlite", "places")
        try write("Library/Application Support/Firefox/Profiles/abc.default-release/lock", "")
        try write("Library/Application Support/Google/Chrome/Default/Bookmarks", #"{"roots":{}}"#)
        try write("Library/Application Support/Google/Chrome/Default/Cookies", "never")
        try write("Library/Fonts/Mine.ttf", "font")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Downloads"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Downloads/link"),
                                                   withDestinationURL: home.appendingPathComponent("Documents/taxes.txt"))
        try write("Applications/Example.app/Contents/Info.plist", """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>org.mozilla.firefox</string>
        <key>CFBundleName</key><string>Firefox</string>
        <key>CFBundleShortVersionString</key><string>133.0</string>
        </dict></plist>
        """)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ path: String, _ text: String) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func source(_ categories: Set<ExportCategory> = Set(ExportCategory.allCases)) -> ExportSource {
        ExportSource(
            home: home, userName: "mover", categories: categories,
            look: LookSettings(wallpaper: home.appendingPathComponent("Pictures/beach.jpg").path, darkMode: true, accentColor: 0),
            identity: IdentitySettings(fullName: "Mo Ver", locale: "de_DE", timezone: "Europe/Berlin", keyboardLayout: "de"),
            wifi: WifiNetwork(ssid: "Home & <Net>", security: .wpa2Personal, password: "s3cret&pass"),
            applicationFolders: [home.appendingPathComponent("Applications")])
    }

    private func boxText(_ path: String) throws -> String {
        String(decoding: try Data(contentsOf: box.appendingPathComponent(path)), as: UTF8.self)
    }

    func testWindowsShapedLayout() throws {
        let manifest = try BoxExporter().export(source(), to: box, mode: .copyIn)
        XCTAssertEqual(manifest.source, "macos")
        XCTAssertEqual(manifest.profile, "mover")
        XCTAssertEqual(manifest.mode, .copyIn)

        let u = "Users/mover"
        XCTAssertEqual(try boxText("\(u)/Documents/taxes.txt"), "tax-return")
        XCTAssertEqual(try boxText("\(u)/Documents/Work/plan.md"), "the plan")
        XCTAssertEqual(try boxText("\(u)/Videos/clip.mov"), "movie", "Movies maps to Videos")
        XCTAssertEqual(try boxText("\(u)/Music/song.mp3"), "song")
        XCTAssertEqual(try boxText("\(u)/Desktop/note.txt"), "desk")
        XCTAssertEqual(try boxText("\(u)/AppData/Roaming/Mozilla/Firefox/Profiles/abc.default-release/places.sqlite"), "places")
        XCTAssertTrue(try boxText("\(u)/AppData/Roaming/Mozilla/Firefox/profiles.ini").contains("Profiles/abc.default-release"))
        XCTAssertEqual(try boxText("\(u)/AppData/Local/Google/Chrome/User Data/Default/Bookmarks"), #"{"roots":{}}"#)
        XCTAssertEqual(try boxText("\(u)/AppData/Local/Microsoft/Windows/Fonts/Mine.ttf"), "font")
        XCTAssertEqual(try boxText("wootc/install/slurp/wallpaper.jpg"), "beach-picture")

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: box.appendingPathComponent("\(u)/Documents/.DS_Store").path))
        XCTAssertFalse(fm.fileExists(atPath: box.appendingPathComponent(
            "\(u)/AppData/Roaming/Mozilla/Firefox/Profiles/abc.default-release/lock").path))
        XCTAssertFalse(fm.fileExists(atPath: box.appendingPathComponent(
            "\(u)/AppData/Local/Google/Chrome/User Data/Default/Cookies").path), "only bookmarks and history")
        XCTAssertFalse(fm.fileExists(atPath: box.appendingPathComponent("\(u)/Downloads/link").path))
        XCTAssertFalse(fm.fileExists(atPath: box.appendingPathComponent("\(u)/Pictures/Photos Library.photoslibrary").path))
    }

    func testManifestHashesEveryFile() throws {
        let manifest = try BoxExporter().export(source(), to: box)
        XCTAssertFalse(manifest.files.isEmpty)
        for entry in manifest.files {
            let data = try Data(contentsOf: box.appendingPathComponent(entry.path))
            XCTAssertEqual(Int64(data.count), entry.size, entry.path)
            XCTAssertEqual(SHA256Stream.hex(data), entry.sha256, entry.path)
        }
        let onDisk = try JSONDecoder().decode(BoxManifest.self, from: Data(contentsOf: box.appendingPathComponent(BoxManifest.fileName)))
        XCTAssertEqual(onDisk, manifest)
        XCTAssertEqual(manifest.totals["files"]?.files, manifest.files.filter { $0.category == .files }.count)
    }

    func testSkipRules() throws {
        let manifest = try BoxExporter().export(source(), to: box)
        func reason(_ suffix: String) -> BoxManifest.Skipped.Reason? {
            manifest.skipped.first { $0.source.hasSuffix(suffix) }?.reason
        }
        XCTAssertEqual(reason("Documents/a:b.txt"), .nameNotValid)
        if caseSensitive {
            XCTAssertEqual(reason("Documents/case.txt"), .nameCollision, "Case.txt sorts first and wins")
        }
        XCTAssertEqual(reason("Downloads/link"), .symbolicLink, "\(manifest.skipped)")
        XCTAssertEqual(reason("Photos Library.photoslibrary"), .photosLibrary)
        XCTAssertEqual(try boxText("Users/mover/Documents/Case.txt"), "upper")
    }

    func testOnlyTheSelectedCategories() throws {
        let manifest = try BoxExporter().export(source([.files]), to: box)
        XCTAssertEqual(Set(manifest.files.map(\.category)), [.files])
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.appendingPathComponent("wootc").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.appendingPathComponent("Users/mover/AppData").path))
    }

    func testMeasureMatchesTheExport() throws {
        let measured = BoxExporter().measure(source())
        let manifest = try BoxExporter().export(source(), to: box)
        for category in ExportCategory.allCases {
            XCTAssertEqual(measured[category]?.bytes, manifest.totals[category.rawValue]?.bytes, category.rawValue)
            XCTAssertEqual(measured[category]?.files, manifest.totals[category.rawValue]?.files, category.rawValue)
        }
    }

    func testLookAndIdentityGoToSlurp() throws {
        _ = try BoxExporter().export(source(), to: box)
        let slurp = try JSONDecoder().decode([String: String].self,
                                             from: Data(contentsOf: box.appendingPathComponent("wootc/install/slurp/slurp.json")))
        XCTAssertEqual(slurp["wallpaper"], "wallpaper.jpg")
        XCTAssertEqual(slurp["darkMode"], "true")
        XCTAssertEqual(slurp["accentColor"], "#E0383E")
        XCTAssertEqual(slurp["fullName"], "Mo Ver")
        XCTAssertEqual(slurp["timezone"], "Europe/Berlin")
        XCTAssertEqual(slurp["keyboardLayout"], "de")
        XCTAssertNil(slurp["password"])
    }

    func testAppleWallpaperStaysOnTheMac() throws {
        var src = source([.look])
        src.look?.wallpaper = "/System/Library/Desktop Pictures/Sonoma.heic"
        let manifest = try BoxExporter().export(src, to: box)
        XCTAssertTrue(manifest.skipped.contains { $0.reason == .appleWallpaper })
        let slurp = try JSONDecoder().decode([String: String].self,
                                             from: Data(contentsOf: box.appendingPathComponent("wootc/install/slurp/slurp.json")))
        XCTAssertNil(slurp["wallpaper"])
        XCTAssertEqual(slurp["darkMode"], "true")
    }

    func testWifiProfileShape() throws {
        _ = try BoxExporter().export(source([.wifi]), to: box)
        let files = try FileManager.default.contentsOfDirectory(atPath: box.appendingPathComponent("wootc/install/wifi").path)
        XCTAssertEqual(files, ["Home & _Net_.xml"])
        let xml = try boxText("wootc/install/wifi/\(files[0])")
        XCTAssertTrue(xml.contains("<name>Home &amp; &lt;Net&gt;</name>"))
        XCTAssertTrue(xml.contains("<authentication>WPA2PSK</authentication>"))
        XCTAssertTrue(xml.contains("<keyMaterial>s3cret&amp;pass</keyMaterial>"))
        let open = BoxExporter.wlanProfileXML(WifiNetwork(ssid: "Cafe", security: .open, password: nil))
        XCTAssertTrue(open.contains("<authentication>open</authentication>"))
        XCTAssertFalse(open.contains("sharedKey"))
    }

    func testAppsList() throws {
        _ = try BoxExporter().export(source([.apps]), to: box)
        struct Apps: Decodable { struct App: Decodable { var bundleId: String; var name: String }; var source: String; var apps: [App] }
        let apps = try JSONDecoder().decode(Apps.self, from: Data(contentsOf: box.appendingPathComponent("macos/apps.json")))
        XCTAssertEqual(apps.source, "macos")
        XCTAssertEqual(apps.apps.map(\.bundleId), ["org.mozilla.firefox"])
    }

    func testHelpers() {
        XCTAssertTrue(BoxExporter.isValidExFATName("Report 2026.pdf"))
        XCTAssertFalse(BoxExporter.isValidExFATName("a:b"))
        XCTAssertFalse(BoxExporter.isValidExFATName("what?"))
        XCTAssertFalse(BoxExporter.isValidExFATName(String(repeating: "x", count: 256)))
        XCTAssertEqual(BoxExporter.xkbLayout(forInputSource: "com.apple.keylayout.German"), "de")
        XCTAssertEqual(BoxExporter.xkbLayout(forInputSource: "com.apple.keylayout.ABC"), "us")
        XCTAssertNil(BoxExporter.xkbLayout(forInputSource: "com.apple.inputmethod.Kotoeri"))
        XCTAssertEqual(BoxExporter.accentHex(4), "#007AFF")
        XCTAssertNil(BoxExporter.accentHex(9))
        XCTAssertTrue(BoxExporter.isAppleWallpaper("/System/Library/Desktop Pictures/Sequoia.heic"))
        XCTAssertFalse(BoxExporter.isAppleWallpaper("/Users/mo/Pictures/cat.jpg"))
    }

    func testSHA256KnownValues() {
        XCTAssertEqual(SHA256Stream.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256Stream.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        var stream = SHA256Stream()
        for _ in 0..<1000 { stream.update(Data(repeating: 0x61, count: 1000)) }
        XCTAssertEqual(stream.finish(), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }
}
