import Foundation

struct Bot: Codable, Identifiable, Hashable {
    let id, name, instructions: String
    let lastMessage: String?
}
struct Schedule: Decodable, Identifiable {
    let id, prompt, cron, timezone: String
    let enabled: Bool
}
struct Connection: Decodable, Identifiable {
    let id, app, status: String
    let connectLink: URL?
}
struct Integration: Decodable, Identifiable {
    let slug, name: String
    var id: String { slug }
}
struct Question: Decodable, Identifiable {
    struct Action: Decodable { let tool: String }
    let id, question: String
    let options: [String]
    let action: Action?
    let multiple: Bool
}
struct Event: Decodable, Identifiable {
    let id: Int
    let type: String
    let text, status, message, questionId: String?
    let question: Question?
}
struct Run: Decodable, Identifiable {
    let id, prompt: String
    var status: String
    var events: [Event]?
    var active: Bool { ["queued", "running"].contains(status) }
    var reply: String { events?.compactMap(\.text).joined() ?? "" }
}
struct History: Decodable { let runs: [Run] }
struct ObjectID: Decodable { let id: String }
struct Device: Decodable, Identifiable {
    let id, name, publicKey: String
    let revokedAt: String?
}

enum JSONValue: Codable {
    case object([String:JSONValue]), array([JSONValue]), string(String), number(Decimal), bool(Bool), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Decimal.self) { self = .number(n) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String:JSONValue].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case let .string(v): try c.encode(v)
        case let .number(v): try c.encode(v)
        case let .bool(v): try c.encode(v)
        case let .array(v): try c.encode(v)
        case let .object(v): try c.encode(v)
        }
    }
}
struct Approval: Decodable, Identifiable {
    let id, botId, agentName, tool, summary, argsHash, status, expiresAt, createdAt, origin: String
    let tier: Int
    let args: JSONValue
    let resultDetail: String?
    func details() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(args), as: UTF8.self)
    }
}
struct Appearance: Codable {
    var angle: Double
    var color, shape: Int
    var voice: String?
    static func defaults(_ id: String) -> Self {
        let index = id.utf8.reduce(0) { ($0 * 31 + Int($1)) % 997 }
        return Self(angle: Double(index % 9 - 4) * 30, color: index % 8, shape: index % 5)
    }
}
struct Preferences: Codable {
    var agents: [String:Appearance]?
    var gestures, captions, speakReplies: Bool?
    var publicMode: String?
    func style(_ id: String) -> Appearance { agents?[id] ?? .defaults(id) }
}
