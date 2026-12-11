import Foundation
import Security

/// Uploads optimized files to an ImageKit media library.
///
/// ImageKit's Swift SDK is built for iOS apps that fetch one-time upload tokens from a
/// server of their own. A Mac app holding the account's private key only needs the one
/// server-side upload endpoint, so this talks to it directly rather than adding the SDK.
enum ImageKit {
    static let folderKey = "imageKitFolder"
    static let asksForFolderKey = "imageKitAsksForFolder"
    static let defaultFolder = "/"

    static var folder: String {
        let stored = UserDefaults.standard.string(forKey: folderKey) ?? ""
        return stored.isEmpty ? defaultFolder : stored
    }

    static var asksForFolder: Bool { UserDefaults.standard.bool(forKey: asksForFolderKey) }

    /// Lotties go up byte-for-byte: Burrito can't optimize them, and a re-encode could
    /// break what the app's players expect.
    private static let passthroughExtensions: Set<String> = ["json", "lottie"]

    static func isPassthrough(_ file: URL) -> Bool {
        passthroughExtensions.contains(file.pathExtension.lowercased())
    }

    /// The name a passthrough file is uploaded under, following the web-safe setting.
    static func passthroughName(for file: URL) -> String {
        guard FileNaming.isWebSafe else { return file.lastPathComponent }
        let stem = FileNaming.webSafe(file.deletingPathExtension().lastPathComponent)
        return "\(stem).\(file.pathExtension.lowercased())"
    }

    private static let endpoint: URL = {
        let production = URL(string: "https://upload.imagekit.io/api/v1/files/upload")!
        #if DEBUG
        // Tests point Debug builds at a local fake; Release always talks to ImageKit.
        if let override = ProcessInfo.processInfo.environment["BURRITO_IMAGEKIT_ENDPOINT"].flatMap(URL.init(string:)) {
            return override
        }
        #endif
        return production
    }()

    enum UploadError: LocalizedError {
        case rejected(status: Int, message: String)
        case unreadableResponse

        var errorDescription: String? {
            switch self {
            case let .rejected(_, message): message
            case .unreadableResponse: "ImageKit sent back something Burrito couldn't read."
            }
        }
    }

    private static let numberedAttempts = 20

    /// Upload one file and return its CDN URL.
    ///
    /// Never replaces a live file: every attempt asks ImageKit to refuse rather than
    /// overwrite. A taken name is numbered the way Burrito numbers local files
    /// (`name-2.png`, `name-3.png`), since ImageKit's own unique names use `_` and random
    /// characters. Only if every number is taken, or the refusal isn't a name clash, does
    /// the last attempt fall back to ImageKit's unique name.
    static func upload(_ file: URL, named name: String? = nil, to folder: String, privateKey: String) async throws -> URL {
        let fileName = name ?? file.lastPathComponent
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        for number in 1...numberedAttempts {
            let candidate = number == 1 ? fileName
                : ext.isEmpty ? "\(stem)-\(number)" : "\(stem)-\(number).\(ext)"
            do {
                return try await send(file, as: candidate, to: folder, privateKey: privateKey, uniqueName: false)
            } catch let UploadError.rejected(400, message) where isNameClash(message) {
                continue
            } catch UploadError.rejected(status: 400, _) {
                break
            }
        }
        return try await send(file, as: fileName, to: folder, privateKey: privateKey, uniqueName: true)
    }

    private static func isNameClash(_ message: String) -> Bool {
        let message = message.lowercased()
        return message.contains("exist") || message.contains("already")
    }

    private static func send(_ file: URL, as fileName: String, to folder: String, privateKey: String, uniqueName: Bool) async throws -> URL {
        let boundary = "burrito-\(UUID().uuidString)"
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let credentials = Data("\(privateKey):".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("fileName", fileName)
        field("folder", folder)
        field("useUniqueFileName", uniqueName ? "true" : "false")
        field("overwriteFile", "false")
        body.append(Data((
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n"
        ).utf8))
        body.append(try Data(contentsOf: file))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let (data, response) = try await URLSession.shared.upload(for: request, from: body)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard (200..<300).contains(status) else {
            let message = json?["message"] as? String ?? "ImageKit refused the upload (\(status))."
            throw UploadError.rejected(status: status, message: message)
        }
        guard let link = (json?["url"] as? String).flatMap(URL.init(string:)) else {
            throw UploadError.unreadableResponse
        }
        return link
    }
}

/// The last few uploads, each kept as the set of links it produced, for the menu-bar menu.
enum RecentUploads {
    struct Upload: Codable {
        let date: Date
        let links: [URL]
    }

    private static let storageKey = "recentImageKitUploads"
    static let limit = 5

    static var all: [Upload] {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [] }
        return (try? JSONDecoder().decode([Upload].self, from: data)) ?? []
    }

    static func add(_ links: [URL]) {
        guard !links.isEmpty else { return }
        let uploads = Array(([Upload(date: Date(), links: links)] + all).prefix(limit))
        if let data = try? JSONEncoder().encode(uploads) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}

/// The ImageKit private key, kept in the login keychain rather than in preferences.
enum ImageKitKey {
    private static let service = "com.arjoon.burrito.imagekit"
    private static let account = "privateKey"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// Whether a key is saved, without reading it - reading the secret can prompt for
    /// keychain access, checking for the item does not.
    static var exists: Bool {
        var attributes = query
        attributes[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(attributes as CFDictionary, nil) == errSecSuccess
    }

    static func read() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return remove() }
        let data = Data(trimmed.utf8)
        if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func remove() {
        SecItemDelete(query as CFDictionary)
    }
}
