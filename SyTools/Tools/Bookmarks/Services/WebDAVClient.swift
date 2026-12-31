import Foundation

nonisolated struct WebDAVConfig: Sendable, Equatable {
    var serverURL: String
    var username: String
    var password: String
    var folder: String
}

nonisolated struct WebDAVFile: Sendable {
    var name: String
    var url: URL
    var lastModified: Date?
    var isDirectory: Bool
}

nonisolated enum WebDAVError: LocalizedError {
    case invalidURL
    case unauthorized
    case http(Int)
    case network(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidURL: "服务器地址无效"
        case .unauthorized: "用户名或密码错误（401）"
        case .http(let code): "服务器返回错误 \(code)"
        case .network(let message): message
        case .invalidResponse: "服务器返回的内容无法识别"
        }
    }
}

/// 最小可用的 WebDAV 客户端：PROPFIND / MKCOL / PUT / GET / DELETE。
nonisolated struct WebDAVClient: Sendable {
    let config: WebDAVConfig

    private var serverBase: URL? {
        let trimmed = config.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host() != nil
        else { return nil }
        return url
    }

    private var folderComponents: [String] {
        config.folder.split(separator: "/").map(String.init).filter { !$0.isEmpty }
    }

    var folderURL: URL? {
        guard var url = serverBase else { return nil }
        for component in folderComponents {
            url.append(path: component, directoryHint: .isDirectory)
        }
        return Self.withTrailingSlash(url)
    }

    func fileURL(named name: String) -> URL? {
        folderURL?.appending(path: name, directoryHint: .notDirectory)
    }

    // MARK: - 操作

    func list() async throws -> [WebDAVFile] {
        guard let folder = folderURL else { throw WebDAVError.invalidURL }
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:getlastmodified/><d:resourcetype/></d:prop></d:propfind>
        """
        let (data, response) = try await send(
            "PROPFIND", url: folder, body: Data(body.utf8),
            headers: ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"]
        )
        if response.statusCode == 404 { return [] }
        guard (200..<300).contains(response.statusCode) else { throw WebDAVError.http(response.statusCode) }
        return try Self.parseMultistatus(data, folderURL: folder)
    }

    /// 逐级创建远程目录；已存在（405）不算错误。
    func ensureFolder() async throws {
        guard var url = serverBase else { throw WebDAVError.invalidURL }
        for component in folderComponents {
            url.append(path: component, directoryHint: .isDirectory)
            let (_, response) = try await send("MKCOL", url: Self.withTrailingSlash(url))
            guard [200, 201, 204, 301, 405].contains(response.statusCode) else {
                throw WebDAVError.http(response.statusCode)
            }
        }
    }

    func upload(_ data: Data, named name: String) async throws {
        guard let url = fileURL(named: name) else { throw WebDAVError.invalidURL }
        let (_, response) = try await send("PUT", url: url, body: data, headers: ["Content-Type": "application/json; charset=utf-8"])
        guard (200..<300).contains(response.statusCode) else { throw WebDAVError.http(response.statusCode) }
    }

    func download(_ url: URL) async throws -> Data {
        let (data, response) = try await send("GET", url: url)
        guard (200..<300).contains(response.statusCode) else { throw WebDAVError.http(response.statusCode) }
        return data
    }

    func delete(_ url: URL) async throws {
        let (_, response) = try await send("DELETE", url: url)
        guard (200..<300).contains(response.statusCode) || response.statusCode == 404 else {
            throw WebDAVError.http(response.statusCode)
        }
    }

    // MARK: - 底层

    private func send(_ method: String, url: URL, body: Data? = nil, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpBody = body
        let token = Data("\(config.username):\(config.password)".utf8).base64EncodedString()
        request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw WebDAVError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.invalidResponse }
        if http.statusCode == 401 { throw WebDAVError.unauthorized }
        return (data, http)
    }

    private static func withTrailingSlash(_ url: URL) -> URL {
        let string = url.absoluteString
        return string.hasSuffix("/") ? url : (URL(string: string + "/") ?? url)
    }

    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    static func parseMultistatus(_ data: Data, folderURL: URL) throws -> [WebDAVFile] {
        let document: XMLDocument
        do {
            document = try XMLDocument(data: data)
        } catch {
            throw WebDAVError.invalidResponse
        }
        let folderPath = folderURL.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var files: [WebDAVFile] = []
        for response in (try? document.nodes(forXPath: "//*[local-name()='response']")) ?? [] {
            guard let href = (try? response.nodes(forXPath: "./*[local-name()='href']"))?.first?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: href, relativeTo: folderURL)?.absoluteURL
            else { continue }
            let path = url.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if path == folderPath { continue }
            let isDirectory = !((try? response.nodes(forXPath: ".//*[local-name()='collection']")) ?? []).isEmpty
            let modifiedText = (try? response.nodes(forXPath: ".//*[local-name()='getlastmodified']"))?.first?.stringValue
            files.append(WebDAVFile(
                name: url.lastPathComponent,
                url: url,
                lastModified: modifiedText.flatMap { httpDateFormatter.date(from: $0.trimmingCharacters(in: .whitespacesAndNewlines)) },
                isDirectory: isDirectory
            ))
        }
        return files
    }
}

/// 密码和 API Key 保存在这台 Mac 的登录钥匙串里。默认是 WebDAV 密码的位置。
/// 打开「同步设置」后，API Key 另有一份放在 iCloud 钥匙串（`ICloudKeychain`），平时用的始终是这一份。
nonisolated enum Keychain {
    static let webDAVService = "com.syferie.SyTools.webdav"

    static func password(account: String, service: String = webDAVService) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func setPassword(_ password: String, account: String, service: String = webDAVService, label: String = "SyTools WebDAV") {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if password.isEmpty {
            SecItemDelete(query as CFDictionary)
            return
        }
        let data = Data(password.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = label
            SecItemAdd(item as CFDictionary, nil)
        }
    }
}
