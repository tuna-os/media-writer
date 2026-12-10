import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// What the person can bring (macos/docs/MIGRATION.md, "What to bring").
/// Exporter v1 covers these; Safari, Mail and Photos come later.
public enum ExportCategory: String, Codable, CaseIterable, Comparable {
    /// Desktop, Documents, Downloads, Pictures, Music, Movies (as Videos).
    case files
    case firefox
    /// Chrome bookmarks and history. Passwords stay in the macOS keychain.
    case chrome
    /// Fonts that the person added (~/Library/Fonts), never system fonts.
    case fonts
    /// Wallpaper (only one the person added, D14), dark mode, accent colour.
    case look
    /// The current network only (D8).
    case wifi
    /// Full name, language, time zone, keyboard. Never the password.
    case identity
    /// The bundle IDs of installed apps, for the app map (D13).
    case apps

    public static func < (lhs: ExportCategory, rhs: ExportCategory) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct LookSettings: Codable, Equatable {
    /// The current desktop picture (NSWorkspace.desktopImageURL).
    public var wallpaper: String?
    /// `AppleInterfaceStyle` is "Dark".
    public var darkMode: Bool?
    /// `AppleAccentColor`: -1 graphite, 0 red, 1 orange, 2 yellow, 3 green,
    /// 4 blue (also when the key is missing), 5 purple, 6 pink.
    public var accentColor: Int?

    public init(wallpaper: String? = nil, darkMode: Bool? = nil, accentColor: Int? = nil) {
        self.wallpaper = wallpaper
        self.darkMode = darkMode
        self.accentColor = accentColor
    }
}

public struct IdentitySettings: Codable, Equatable {
    public var fullName: String?
    /// For example "en_US".
    public var locale: String?
    /// For example "Europe/Berlin".
    public var timezone: String?
    /// The XKB layout, for example "de" (see `xkbLayout(forInputSource:)`).
    public var keyboardLayout: String?

    public init(fullName: String? = nil, locale: String? = nil, timezone: String? = nil, keyboardLayout: String? = nil) {
        self.fullName = fullName
        self.locale = locale
        self.timezone = timezone
        self.keyboardLayout = keyboardLayout
    }
}

public struct WifiNetwork: Codable, Equatable {
    public enum Security: String, Codable, Equatable {
        case open
        case wpa2Personal = "wpa2-personal"
        case wpa3Personal = "wpa3-personal"
    }

    public var ssid: String
    public var security: Security
    /// From the keychain after one prompt, or typed by the person (D8).
    public var password: String?

    public init(ssid: String, security: Security, password: String?) {
        self.ssid = ssid
        self.security = security
        self.password = password
    }
}

/// The input of one export.
public struct ExportSource {
    public var home: URL
    /// The macOS short name. The box profile has the same name, so the
    /// importers match it to the Linux account (or use the one-profile rule).
    public var userName: String
    public var categories: Set<ExportCategory>
    public var look: LookSettings?
    public var identity: IdentitySettings?
    public var wifi: WifiNetwork?
    /// Folders to scan for `.app` bundles.
    public var applicationFolders: [URL]

    public init(home: URL, userName: String, categories: Set<ExportCategory>, look: LookSettings? = nil,
                identity: IdentitySettings? = nil, wifi: WifiNetwork? = nil, applicationFolders: [URL] = []) {
        self.home = home
        self.userName = userName
        self.categories = categories
        self.look = look
        self.identity = identity
        self.wifi = wifi
        self.applicationFolders = applicationFolders
    }
}

/// `tunaos-move.json` at the root of the box (D3).
public struct BoxManifest: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        public var category: ExportCategory
        /// The path in the box, with "/" separators.
        public var path: String
        public var size: Int64
        /// Empty in a dry run.
        public var sha256: String
    }

    public struct Skipped: Codable, Equatable {
        public enum Reason: String, Codable, Equatable {
            /// D15: the file is only in iCloud. A copy would download it.
            case iCloudOnly = "icloud-only"
            /// exFAT cannot hold the name.
            case nameNotValid = "name-not-valid"
            /// Another name in the folder differs only in case.
            case nameCollision = "name-collision"
            case symbolicLink = "symbolic-link"
            case unreadable
            /// D14: Apple's wallpapers stay with Apple.
            case appleWallpaper = "apple-wallpaper"
            case photosLibrary = "photos-library"
        }

        public var category: ExportCategory
        /// Relative to the home folder, or the full path outside it.
        public var source: String
        public var reason: Reason
        public var size: Int64
    }

    public struct Total: Codable, Equatable {
        public var files: Int
        public var bytes: Int64
    }

    public static let fileName = "tunaos-move.json"
    public static let currentVersion = 1

    public var version: Int
    /// Always "macos". The Windows-shaped layout is for the importers; this
    /// key tells the truth (D3).
    public var source: String
    public var createdAt: String
    /// The profile directory under `Users/`.
    public var profile: String
    public var mode: ImportMode?
    public var macOSVersion: String?
    public var model: String?
    public var generation: MacGeneration?
    public var totals: [String: Total]
    public var files: [Entry]
    public var skipped: [Skipped]
}

public enum ExportError: Error, Equatable {
    case boxNotADirectory(String)
    case writeFailed(String)
}

/// Writes the selected categories into the moving box in the Windows-shaped
/// layout that the wootc importers read (D3):
///
///     tunaos-move.json
///     Users/<name>/{Desktop,Documents,Downloads,Pictures,Music,Videos}/...
///     Users/<name>/AppData/Roaming/Mozilla/Firefox/{profiles.ini,Profiles/...}
///     Users/<name>/AppData/Local/Google/Chrome/User Data/Default/{Bookmarks,History}
///     Users/<name>/AppData/Local/Microsoft/Windows/Fonts/...
///     wootc/install/slurp/{slurp.json,wallpaper.<ext>}
///     wootc/install/wifi/<ssid>.xml
///     macos/apps.json
///
/// Each file is copied as plain bytes: no extended attributes, so macOS
/// writes no `._` AppleDouble files to the exFAT box.
public struct BoxExporter {
    public static let folders: [(mac: String, box: String)] = [
        ("Desktop", "Desktop"), ("Documents", "Documents"), ("Downloads", "Downloads"),
        ("Pictures", "Pictures"), ("Music", "Music"), ("Movies", "Videos"),
    ]

    /// Names that macOS makes for itself. They are not the person's files.
    static let ignoredNames: Set<String> = [".DS_Store", ".localized", "Icon\r", ".parentlock", "parent.lock", "lock"]

    public var now: () -> Date

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Sizes for the category list and the planner. Copies nothing.
    public func measure(_ source: ExportSource) -> [ExportCategory: BoxManifest.Total] {
        var run = Run(source: source, box: nil)
        run.collect()
        var totals: [ExportCategory: BoxManifest.Total] = [:]
        for entry in run.entries {
            var total = totals[entry.category] ?? BoxManifest.Total(files: 0, bytes: 0)
            total.files += 1
            total.bytes += entry.size
            totals[entry.category] = total
        }
        return totals
    }

    public func export(_ source: ExportSource, to box: URL, mode: ImportMode? = nil,
                       profile: MacProfile? = nil) throws -> BoxManifest {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: box.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ExportError.boxNotADirectory(box.path)
        }
        var run = Run(source: source, box: box)
        run.collect()
        try run.writeGenerated()
        var files: [BoxManifest.Entry] = []
        for planned in run.entries {
            switch planned.content {
            case .file(let url):
                do {
                    let (size, digest) = try Self.copy(url, to: box.appendingPathComponent(planned.path))
                    files.append(BoxManifest.Entry(category: planned.category, path: planned.path, size: size, sha256: digest))
                } catch {
                    run.skipped.append(BoxManifest.Skipped(category: planned.category, source: url.path,
                                                           reason: .unreadable, size: planned.size))
                }
            case .data(let data):
                files.append(BoxManifest.Entry(category: planned.category, path: planned.path,
                                               size: Int64(data.count), sha256: SHA256Stream.hex(data)))
            }
        }
        var totals: [String: BoxManifest.Total] = [:]
        for entry in files {
            var total = totals[entry.category.rawValue] ?? BoxManifest.Total(files: 0, bytes: 0)
            total.files += 1
            total.bytes += entry.size
            totals[entry.category.rawValue] = total
        }
        let formatter = ISO8601DateFormatter()
        let manifest = BoxManifest(
            version: BoxManifest.currentVersion, source: "macos", createdAt: formatter.string(from: now()),
            profile: source.userName, mode: mode, macOSVersion: profile?.os.productVersion,
            model: profile?.hardware.model, generation: profile.map { MacClassifier.classify($0).generation },
            totals: totals, files: files, skipped: run.skipped)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        let target = box.appendingPathComponent(BoxManifest.fileName)
        let partial = box.appendingPathComponent(BoxManifest.fileName + ".partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: data) else {
            throw ExportError.writeFailed(partial.path)
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: partial, to: target)
        return manifest
    }

    // ── one export run ────────────────────────────────────────────────────

    struct Planned {
        enum Content {
            case file(URL)
            case data(Data)
        }

        var category: ExportCategory
        var path: String
        var size: Int64
        var content: Content
    }

    struct Run {
        var source: ExportSource
        var box: URL?
        var entries: [Planned] = []
        var skipped: [BoxManifest.Skipped] = []
        /// Lowercased box paths, for the case-insensitive exFAT name check.
        var taken: Set<String> = []

        var profileRoot: String { "Users/\(source.userName)" }

        mutating func collect() {
            let home = source.home
            let categories = source.categories
            if categories.contains(.files) {
                for (mac, box) in BoxExporter.folders {
                    addTree(home.appendingPathComponent(mac), to: "\(profileRoot)/\(box)", category: .files)
                }
            }
            let support = home.appendingPathComponent("Library/Application Support")
            if categories.contains(.firefox) {
                let firefox = support.appendingPathComponent("Firefox")
                let target = "\(profileRoot)/AppData/Roaming/Mozilla/Firefox"
                for name in ["profiles.ini", "installs.ini"] {
                    addFile(firefox.appendingPathComponent(name), to: "\(target)/\(name)", category: .firefox)
                }
                addTree(firefox.appendingPathComponent("Profiles"), to: "\(target)/Profiles", category: .firefox)
            }
            if categories.contains(.chrome) {
                let chrome = support.appendingPathComponent("Google/Chrome/Default")
                let target = "\(profileRoot)/AppData/Local/Google/Chrome/User Data/Default"
                for name in ["Bookmarks", "History"] {
                    addFile(chrome.appendingPathComponent(name), to: "\(target)/\(name)", category: .chrome)
                }
            }
            if categories.contains(.fonts) {
                addTree(home.appendingPathComponent("Library/Fonts"),
                        to: "\(profileRoot)/AppData/Local/Microsoft/Windows/Fonts", category: .fonts)
            }
            if categories.contains(.look), let wallpaper = source.look?.wallpaper {
                let url = URL(fileURLWithPath: wallpaper)
                if BoxExporter.isAppleWallpaper(wallpaper) {
                    skipped.append(BoxManifest.Skipped(category: .look, source: wallpaper, reason: .appleWallpaper,
                                                       size: BoxExporter.size(of: url) ?? 0))
                } else {
                    let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension.lowercased()
                    addFile(url, to: "wootc/install/slurp/wallpaper.\(ext)", category: .look)
                }
            }
            if let slurp = slurpJSON() {
                entries.append(Planned(category: categories.contains(.look) ? .look : .identity,
                                       path: "wootc/install/slurp/slurp.json", size: Int64(slurp.count),
                                       content: .data(slurp)))
            }
            if categories.contains(.wifi), let network = source.wifi {
                let xml = Data(BoxExporter.wlanProfileXML(network).utf8)
                entries.append(Planned(category: .wifi, path: "wootc/install/wifi/\(BoxExporter.safeName(network.ssid)).xml",
                                       size: Int64(xml.count), content: .data(xml)))
            }
            if categories.contains(.apps) {
                let apps = BoxExporter.applicationsJSON(source.applicationFolders)
                entries.append(Planned(category: .apps, path: "macos/apps.json", size: Int64(apps.count), content: .data(apps)))
            }
        }

        /// The data files that come from settings, not from files.
        func writeGenerated() throws {
            guard let box else { return }
            for entry in entries {
                guard case .data(let data) = entry.content else { continue }
                let url = box.appendingPathComponent(entry.path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard FileManager.default.createFile(atPath: url.path, contents: data) else {
                    throw ExportError.writeFailed(url.path)
                }
            }
        }

        func slurpJSON() -> Data? {
            var slurp: [String: String] = [:]
            if source.categories.contains(.look), let look = source.look {
                if let wallpaper = entries.first(where: { $0.path.hasPrefix("wootc/install/slurp/wallpaper.") }) {
                    slurp["wallpaper"] = (wallpaper.path as NSString).lastPathComponent
                }
                if let dark = look.darkMode { slurp["darkMode"] = dark ? "true" : "false" }
                if let accent = look.accentColor.flatMap(BoxExporter.accentHex) { slurp["accentColor"] = accent }
            }
            if source.categories.contains(.identity), let identity = source.identity {
                slurp["fullName"] = identity.fullName
                slurp["locale"] = identity.locale
                slurp["language"] = identity.locale
                slurp["timezone"] = identity.timezone
                slurp["keyboardLayout"] = identity.keyboardLayout
            }
            guard !slurp.isEmpty else { return nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try? encoder.encode(slurp)
        }

        mutating func addFile(_ url: URL, to path: String, category: ExportCategory) {
            // attributesOfItem does not follow a link (lstat), on macOS and Linux.
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
                return // not there: nothing to bring
            }
            let relative = relativeSource(url)
            let type = attributes[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                skipped.append(BoxManifest.Skipped(category: category, source: relative, reason: .symbolicLink, size: 0))
                return
            }
            guard type == .typeRegular else { return }
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            if BoxExporter.isDataless(url) {
                skipped.append(BoxManifest.Skipped(category: category, source: relative, reason: .iCloudOnly, size: size))
                return
            }
            guard path.split(separator: "/").allSatisfy({ BoxExporter.isValidExFATName(String($0)) }) else {
                skipped.append(BoxManifest.Skipped(category: category, source: relative, reason: .nameNotValid, size: size))
                return
            }
            guard taken.insert(path.lowercased()).inserted else {
                skipped.append(BoxManifest.Skipped(category: category, source: relative, reason: .nameCollision, size: size))
                return
            }
            entries.append(Planned(category: category, path: path, size: size, content: .file(url)))
        }

        mutating func addTree(_ root: URL, to target: String, category: ExportCategory) {
            guard let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey],
                options: []) else { return }
            var items: [URL] = []
            for case let url as URL in enumerator { items.append(url) }
            // Resolve only the folders, never the item itself (it can be a
            // link), so /var and /private/var give the same relative path.
            let rootPath = root.resolvingSymlinksInPath().path
            func relativePath(_ url: URL) -> String? {
                let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
                let full = parent + "/" + url.lastPathComponent
                guard full.hasPrefix(rootPath + "/") else { return nil }
                return String(full.dropFirst(rootPath.count + 1))
            }
            // A stable order, so a collision always drops the same name.
            for url in items.sorted(by: { $0.path < $1.path }) {
                let name = url.lastPathComponent
                guard let relative = relativePath(url) else { continue }
                if BoxExporter.ignoredNames.contains(name) { continue }
                if name.hasSuffix(".photoslibrary") {
                    skipped.append(BoxManifest.Skipped(category: category, source: relativeSource(url),
                                                       reason: .photosLibrary, size: 0))
                    continue
                }
                if relative.split(separator: "/").contains(where: { $0.hasSuffix(".photoslibrary") }) { continue }
                let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
                if type == .typeDirectory { continue }
                addFile(url, to: "\(target)/\(relative)", category: category)
            }
        }

        func relativeSource(_ url: URL) -> String {
            // Never resolve the item itself: it can be a link.
            let home = source.home.resolvingSymlinksInPath().path
            let path = url.deletingLastPathComponent().resolvingSymlinksInPath().path + "/" + url.lastPathComponent
            return path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : url.path
        }
    }

    // ── helpers ───────────────────────────────────────────────────────────

    /// Copies the bytes only (no extended attributes), keeps the
    /// modification time, and returns the size and SHA-256.
    static func copy(_ source: URL, to target: URL) throws -> (Int64, String) {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw ExportError.writeFailed(target.path)
        }
        let output = try FileHandle(forWritingTo: target)
        var hasher = SHA256Stream()
        var size: Int64 = 0
        while true {
            let chunk = input.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(chunk)
            output.write(chunk)
            size += Int64(chunk.count)
        }
        try output.close()
        if let modified = (try? source.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: target.path)
        }
        return (size, hasher.finish())
    }

    static func size(of url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }

    /// A file that "Optimize Mac Storage" moved to iCloud (SF_DATALESS).
    static func isDataless(_ url: URL) -> Bool {
        #if canImport(Darwin)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_flags & 0x4000_0000 != 0
        #else
        return false
        #endif
    }

    /// exFAT forbids these characters and control characters, and limits a
    /// name to 255 UTF-16 units.
    public static func isValidExFATName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", name.utf16.count <= 255 else { return false }
        let forbidden: Set<Character> = ["\"", "*", "/", ":", "<", ">", "?", "\\", "|"]
        return !name.contains { forbidden.contains($0) || ($0.asciiValue.map { $0 < 0x20 } ?? false) }
    }

    /// A file name for the SSID: the invalid characters become "_".
    static func safeName(_ text: String) -> String {
        let mapped = String(text.map { isValidExFATName(String($0)) ? $0 : "_" })
        return mapped.isEmpty ? "network" : mapped
    }

    /// D14: pictures that came with macOS.
    public static func isAppleWallpaper(_ path: String) -> Bool {
        let prefixes = ["/System/Library/Desktop Pictures", "/Library/Desktop Pictures",
                        "/System/Library/CoreServices/DefaultDesktop"]
        let fragments = ["/com.apple.mobileAssetDesktop/", "/Library/Application Support/com.apple.idleassetsd/",
                         "/Library/Caches/Desktop Pictures/"]
        return prefixes.contains(where: { path.hasPrefix($0) }) || fragments.contains(where: { path.contains($0) })
    }

    /// The macOS accent colours as the hex values that wootc-apply-look maps
    /// to the nearest GNOME or KDE accent.
    public static func accentHex(_ value: Int) -> String? {
        switch value {
        case -1: return "#8C8C8C"
        case 0: return "#E0383E"
        case 1: return "#F7821B"
        case 2: return "#FFC600"
        case 3: return "#62BA46"
        case 4: return "#007AFF"
        case 5: return "#953D96"
        case 6: return "#F74F9E"
        default: return nil
        }
    }

    /// macOS input source to XKB layout, for the common layouts. nil when
    /// the map does not know the source: Linux then keeps its default.
    public static func xkbLayout(forInputSource source: String) -> String? {
        let name = source.components(separatedBy: ".").last ?? source
        let map: [String: String] = [
            "US": "us", "ABC": "us", "USExtended": "us", "USInternational-PC": "us",
            "British": "gb", "British-PC": "gb", "Irish": "ie",
            "German": "de", "Austrian": "at", "Swiss German": "ch", "Swiss French": "ch",
            "French": "fr", "French-PC": "fr", "Belgian": "be", "Canadian": "ca", "Canadian-CSA": "ca",
            "Spanish": "es", "Spanish-ISO": "es", "Italian": "it", "Italian-Pro": "it",
            "Portuguese": "pt", "Brazilian": "br", "Brazilian-ABNT2": "br", "Dutch": "nl",
            "Danish": "dk", "Norwegian": "no", "Swedish": "se", "Swedish-Pro": "se", "Finnish": "fi",
            "Polish": "pl", "PolishPro": "pl", "Czech": "cz", "Hungarian": "hu", "Turkish": "tr",
            "Russian": "ru", "Ukrainian": "ua", "Greek": "gr", "Hebrew": "il", "Japanese": "jp",
        ]
        return map[name]
    }

    /// One `netsh wlan export profile key=clear` profile, the shape that
    /// wootc-wifi-bridge reads.
    public static func wlanProfileXML(_ network: WifiNetwork) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&apos;")
        }
        let ssid = escape(network.ssid)
        let auth: String
        switch network.security {
        case .open: auth = "open"
        case .wpa2Personal: auth = "WPA2PSK"
        case .wpa3Personal: auth = "WPA3SAE"
        }
        var key = ""
        if network.security != .open, let password = network.password {
            key = "<sharedKey><keyType>passPhrase</keyType><protected>false</protected>"
                + "<keyMaterial>\(escape(password))</keyMaterial></sharedKey>"
        }
        return """
        <?xml version="1.0"?>
        <WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">
          <name>\(ssid)</name>
          <SSIDConfig><SSID><name>\(ssid)</name></SSID></SSIDConfig>
          <connectionType>ESS</connectionType>
          <connectionMode>auto</connectionMode>
          <MSM><security>
            <authEncryption><authentication>\(auth)</authentication><encryption>\(network.security == .open ? "none" : "AES")</encryption><useOneX>false</useOneX></authEncryption>
            \(key)
          </security></MSM>
        </WLANProfile>

        """
    }

    /// `macos/apps.json`: the bundle ID, name and version of each `.app`.
    static func applicationsJSON(_ folders: [URL]) -> Data {
        struct App: Codable { var bundleId: String; var name: String; var version: String? }
        struct Apps: Codable { var source: String; var apps: [App] }
        var apps: [App] = []
        for folder in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names.sorted() where name.hasSuffix(".app") {
                let plist = folder.appendingPathComponent(name).appendingPathComponent("Contents/Info.plist")
                guard let data = try? Data(contentsOf: plist),
                      let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                      let bundleId = info["CFBundleIdentifier"] as? String else { continue }
                let display = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String
                apps.append(App(bundleId: bundleId, name: display ?? String(name.dropLast(4)),
                                version: info["CFBundleShortVersionString"] as? String))
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(Apps(source: "macos", apps: apps))) ?? Data()
    }
}
