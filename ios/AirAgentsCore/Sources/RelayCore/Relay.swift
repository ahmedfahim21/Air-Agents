#if canImport(CryptoKit) && canImport(Security)
import Foundation
import CryptoKit
import Security

public enum RelayError: LocalizedError {
    case invalid, keychain(OSStatus), unavailable(Int), expired
    public var errorDescription: String? {
        switch self {
        case .invalid: "Invalid Mac relay message or pairing code."
        case .keychain(let status): "Mac relay Keychain error \(status)."
        case .unavailable(let status): "Mac relay unavailable (HTTP \(status))."
        case .expired: "Mac relay request expired."
        }
    }
}

/// Exchange only public codes over a trusted channel. Save just the resulting session key.
public struct RelayPairing {
    private let key = Curve25519.KeyAgreement.PrivateKey()
    public init() {}
    public var code: String { key.publicKey.rawRepresentation.base64EncodedString() }

    public func pair(with code: String, ownerId: String) throws -> RelayChannel {
        guard let data = Data(base64Encoded: code.trimmingCharacters(in: .whitespacesAndNewlines)),
              data != key.publicKey.rawRepresentation, let owner = UUID(uuidString: ownerId)
        else { throw RelayError.invalid }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
        let secret = try key.sharedSecretFromKeyAgreement(with: peer)
        return RelayChannel(key: secret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data("airAgents.relay.v1".utf8),
            sharedInfo: Data(owner.uuidString.utf8), outputByteCount: 32))
    }
}

public struct RelayPrompt: Sendable, Codable, Identifiable {
    public let id: UUID
    public let content: String
    public let expiresAt: Date
    public init(id: UUID = UUID(), content: String, expiresAt: Date) {
        self.id = id
        self.content = content
        self.expiresAt = expiresAt
    }
}

public struct RelayEnvelope: Codable, Sendable, Identifiable {
    public let id: UUID
    public let request: Data
}

public struct RelayChannel: Sendable {
    fileprivate let key: SymmetricKey

    public var id: String {
        HMAC<SHA256>.authenticationCode(for: Data("channel".utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
    }

    public func seal(_ prompt: RelayPrompt) throws -> RelayEnvelope {
        let message = try JSONEncoder().encode(prompt)
        guard message.count < 98_270 else { throw RelayError.invalid }
        let box = try ChaChaPoly.seal(message, using: key, authenticating: Data(prompt.id.uuidString.utf8))
        return RelayEnvelope(id: prompt.id, request: box.combined)
    }

    public func open(_ envelope: RelayEnvelope) throws -> RelayPrompt {
        let bytes = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: envelope.request), using: key,
                                      authenticating: Data(envelope.id.uuidString.utf8))
        let prompt = try JSONDecoder().decode(RelayPrompt.self, from: bytes)
        guard prompt.id == envelope.id else { throw RelayError.invalid }
        guard prompt.expiresAt > Date() else { throw RelayError.expired }
        return prompt
    }

    // A decision authenticates the precise encrypted request including nonce, ID, args and expiry.
    public func decision(for envelope: RelayEnvelope, allow: Bool) throws -> Data {
        _ = try open(envelope)
        let message = Data((allow ? "allow" : "deny").utf8)
        return try ChaChaPoly.seal(message, using: key, authenticating: envelope.request).combined
    }

    public func approved(_ answer: Data, for envelope: RelayEnvelope) throws -> Bool {
        _ = try open(envelope)
        let bytes = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: answer), using: key,
                                      authenticating: envelope.request)
        switch String(decoding: bytes, as: UTF8.self) {
        case "allow": return true
        case "deny": return false
        default: throw RelayError.invalid
        }
    }

    private static func query(_ owner: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.airagents.relay.v1",
         kSecAttrAccount as String: owner.lowercased()]
    }

    public static func load(owner: String) throws -> Self? {
        var query = query(owner)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data, bytes.count == 32
        else { throw RelayError.keychain(status) }
        return Self(key: SymmetricKey(data: bytes))
    }

    public func save(owner: String) throws {
        var query = Self.query(owner)
        query[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw RelayError.keychain(status) }
    }

    public static func forget(owner: String) throws {
        let status = SecItemDelete(query(owner) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw RelayError.keychain(status) }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

public struct RelayAPI: Sendable {
    private let base: URL
    private let token: String
    private static let session = URLSession(configuration: .ephemeral)

    public init(api: URL, token: String, channel: RelayChannel) {
        base = api.appending(path: "relay").appending(path: channel.id)
        self.token = token
    }

    private struct Receipt: Decodable { let id: UUID; let answer: Data? }

    private func call<T: Decodable>(_ id: UUID? = nil, body: Data? = nil) async throws -> T {
        guard base.scheme == "https", base.host != nil, !token.isEmpty else { throw RelayError.invalid }
        var request = URLRequest(url: id.map { base.appending(path: $0.uuidString) } ?? base, timeoutInterval: 8)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data,response) = try await Self.session.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw RelayError.invalid }
        guard http.statusCode == 200 else { throw RelayError.unavailable(http.statusCode) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    public func pending() async throws -> [RelayEnvelope] { try await call() }

    public func send(_ envelope: RelayEnvelope) async throws {
        let receipt: Receipt = try await call(body: JSONEncoder().encode(envelope))
        guard receipt.id == envelope.id else { throw RelayError.invalid }
    }

    public func answer(_ id: UUID, data: Data) async throws {
        let receipt: Receipt = try await call(id, body: JSONEncoder().encode(["answer": data]))
        guard receipt.id == id && receipt.answer == data else { throw RelayError.invalid }
    }

    public func poll(_ id: UUID) async throws -> Data? {
        let receipt: Receipt = try await call(id)
        guard receipt.id == id else { throw RelayError.invalid }
        return receipt.answer
    }
}
#endif
