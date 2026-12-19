import Foundation
import AuthenticationServices
import CryptoKit
import AirAgentsCore

struct Issue: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum Vault {
    static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.airagents.ios",
         kSecAttrAccount as String: key]
    }

    static func read<T: Decodable>(_ key: String, as type: T.Type) throws -> T? {
        var q = query(key)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Issue("Couldn’t read Keychain (\(status)).") }
        return try JSONDecoder().decode(type, from: data)
    }

    static func save(_ key: String, _ item: some Encodable) throws {
        let q = query(key)
        let values = [kSecValueData as String: try JSONEncoder().encode(item),
                      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String:Any]
        var status = SecItemUpdate(q as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(q.merging(values) { _, new in new } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw Issue("Couldn’t save to Keychain (\(status)).") }
    }

    static func delete(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Issue("Couldn’t delete from Keychain (\(status)).") }
    }
}

struct Credentials: Codable {
    let project: URL
    let publishableKey: String
    let session: Session
    var api: URL { project.appending(path: "functions/v1/air") }

    struct Session: Codable {
        struct User: Codable { let id: String }
        let accessToken, refreshToken: String
        let expiresAt: Double
        let user: User
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token", expiresAt = "expires_at", user
        }
    }

    static func exchange(_ url: URL, key: String, grant: String, values: [String:String]) async throws -> Credentials {
        var request = URLRequest(url: url.appending(path: "auth/v1/token").appending(queryItems: [.init(name: "grant_type", value: grant)]))
        request.setValue(key, forHTTPHeaderField: "apikey")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(values)
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response, data)
        return Credentials(project: url, publishableKey: key, session: try JSONDecoder().decode(Session.self, from: data))
    }
}

private func check(_ response: URLResponse, _ data: Data = Data()) throws {
    guard let http = response as? HTTPURLResponse else { throw Issue("Missing server response.") }
    if !(200...299).contains(http.statusCode) {
        let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let detail = (payload?["error"] as? [String:Any])?["message"] as? String
            ?? payload?["error"] as? String ?? payload?["message"] as? String
        throw Issue(detail ?? "Request failed (\(http.statusCode)). Check your connection and sign-in.")
    }
}

@MainActor final class OAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    var session: ASWebAuthenticationSession?
    private var window: UIWindow?
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        guard let window else { preconditionFailure("Sign-in session has no presenting window") }
        return window
    }

    func login(_ project: String, key: String) async throws -> Credentials {
        guard let base = URL(string: project), base.scheme == "https", base.host?.hasSuffix(".supabase.co") == true,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              ["","/"].contains(base.path), key.hasPrefix("sb_publishable_") else {
            throw Issue("Enter the HTTPS Supabase project URL and its publishable key.")
        }
        let verifier = UUID().uuidString + UUID().uuidString
        let digest = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let url = base.appending(path: "auth/v1/authorize").appending(queryItems: [
            .init(name: "provider", value: "google"), .init(name: "redirect_to", value: "airagents://auth/callback"),
            .init(name: "code_challenge", value: digest), .init(name: "code_challenge_method", value: "s256")
        ])
        guard let anchor = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else {
            throw Issue("A foreground window is required to sign in.")
        }
        window = anchor
        defer { session = nil; window = nil }
        let code: String = try await withCheckedThrowingContinuation { continuation in
            session = ASWebAuthenticationSession(url: url, callback: .customScheme("airagents")) { callback, error in
                guard let callback, callback.host == "auth", callback.path == "/callback",
                      let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else {
                    continuation.resume(throwing: error ?? Issue("Authorization failed."))
                    return
                }
                continuation.resume(returning: code)
            }
            session?.presentationContextProvider = self
            guard session?.start() == true else { continuation.resume(throwing: Issue("Cannot open sign-in.")); return }
        }
        return try await Credentials.exchange(base, key: key, grant: "pkce", values: ["auth_code":code,"code_verifier":verifier])
    }
}

@MainActor @Observable final class Client {
    var account: Credentials?
    var error: String?
    var refreshing: Task<Credentials, Error>?
    let oauth = OAuth()

    func restore() {
        do { account = try Vault.read("session", as: Credentials.self) }
        catch { self.error = error.localizedDescription }
    }
    func login(_ project: String, key: String) async throws {
        let new = try await oauth.login(project, key: key)
        try Vault.save("session", new)
        account = new
    }
    func logout() throws {
        refreshing?.cancel()
        refreshing = nil
        try Vault.delete("session")
        account = nil
    }
    func current() async throws -> Credentials {
        guard let a = account else { throw Issue("Please sign in.") }
        guard a.session.expiresAt < Date.now.timeIntervalSince1970 + 90 else { return a }
        if let refreshing { return try await refreshing.value }
        let task = Task {
            let new = try await Credentials.exchange(a.project, key: a.publishableKey, grant: "refresh_token", values: ["refresh_token": a.session.refreshToken])
            try Task.checkCancellation()
            guard new.session.user.id == a.session.user.id else { throw Issue("Account changed.") }
            try Vault.save("session", new)
            account = new
            return new
        }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    private func request(_ path: String, _ method: String, _ body: (any Encodable)?) async throws -> URLRequest {
        let a = try await current()
        guard !path.split(separator: "/").contains("..") else { throw Issue("Invalid path.") }
        var req = URLRequest(url: a.api.appending(path: path), cachePolicy: .reloadIgnoringLocalCacheData)
        req.setValue("Bearer " + a.session.accessToken, forHTTPHeaderField: "Authorization")
        req.setValue(a.publishableKey, forHTTPHeaderField: "apikey")
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        return req
    }
    func data(_ path: String, _ method: String = "GET", _ body: (any Encodable)? = nil) async throws -> Data {
        let request = try await request(path, method, body)
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response, data)
        return data
    }
    func get<T: Decodable>(_ path: String, _ method: String = "GET", _ body: (any Encodable)? = nil) async throws -> T {
        try JSONDecoder().decode(T.self, from: await data(path, method, body))
    }
    func events(_ path: String, after cursor: Int, update: (Event) -> Void) async throws {
        var req = try await request(path, "GET", nil)
        req.setValue(String(cursor), forHTTPHeaderField: "Last-Event-ID")
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        try check(response)
        for try await line in bytes.lines where line.hasPrefix("data:") {
            let event = try JSONDecoder().decode(Event.self, from: Data(line.dropFirst(5).utf8))
            update(event)
            if event.type == "status", let status = event.status, !["queued", "running"].contains(status) { return }
        }
    }
}
