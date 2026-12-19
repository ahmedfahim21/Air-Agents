import Foundation
import RelayCore

/// Claude Code PreToolUse hook. Each invocation waits only for its own authenticated reply.
@main struct AirRelay {
    static func main() async {
        let command = CommandLine.arguments.dropFirst().first
        let env = ProcessInfo.processInfo.environment
        do {
            guard let owner = env["AIR_OWNER_ID"], UUID(uuidString: owner) != nil else {
                throw RelayError.invalid
            }
            switch command {
            case "pair":
                let pairing = RelayPairing()
                print("Enter this Mac code on your iPhone\n\(pairing.code)\nPaste the iPhone code here")
                guard let code = readLine() else { throw RelayError.invalid }
                let channel = try pairing.pair(with: code, ownerId: owner)
                try channel.save(owner: owner)
                print("Confirm this fingerprint matches on the phone\n\(channel.id.prefix(16))")
            case "unpair":
                try RelayChannel.forget(owner: owner)
            case "hook":
                guard let channel = try RelayChannel.load(owner: owner),
                      let token = env["AIR_ACCESS_TOKEN"], let url = env["AIR_API_URL"],
                      let api = URL(string: url) else { throw RelayError.invalid }
                let relay = RelayAPI(api: api, token: token, channel: channel)
                let deadline = ContinuousClock.now.advanced(by: .seconds(100))
                let allowed = try await request(FileHandle.standardInput.readDataToEndOfFile(), channel: channel) { envelope in
                    try await relay.send(envelope)
                    while true {
                        try await Task.sleep(for: .seconds(2))
                        if let answer = try await relay.poll(envelope.id) { return answer }
                        if ContinuousClock.now >= deadline { throw RelayError.expired }
                    }
                }
                respond(allow: allowed)
            default:
                print("Usage: air-relay pair|hook|unpair")
                exit(1)
            }
        } catch {
            FileHandle.standardError.write(Data("Air relay failed. \(error.localizedDescription)\n".utf8))
            if command == "hook" { respond(allow: false) }
            else { exit(1) }
        }
    }

    static func request(_ input: Data, channel: RelayChannel,
                        exchange: @Sendable (RelayEnvelope) async throws -> Data) async throws -> Bool {
        // Keep the original bytes for display. Re-encoding arbitrary tool arguments can round integers.
        guard input.count <= 98_000,
              let hook = try JSONSerialization.jsonObject(with: input) as? [String: Any],
              hook["hook_event_name"] as? String == "PreToolUse",
              let tool = hook["tool_name"] as? String, !tool.isEmpty,
              hook["tool_input"] is [String: Any],
              let content = String(data: input, encoding: .utf8)
        else { throw RelayError.invalid }
        let prompt = RelayPrompt(content: content, expiresAt: Date().addingTimeInterval(100))
        let envelope = try channel.seal(prompt)
        let answer = try await exchange(envelope)
        return try channel.approved(answer, for: envelope)
    }

    private static func respond(allow: Bool) {
        let decision = allow ? "allow" : "deny"
        print(#"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"\#(decision)"}}"#)
    }
}
