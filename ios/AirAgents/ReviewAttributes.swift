import ActivityKit

struct ReviewAttributes: ActivityAttributes {
    let id, name: String
    struct ContentState: Codable, Hashable { let summary: String }
}
