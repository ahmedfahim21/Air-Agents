import Foundation
import RelayCore
import Testing
@testable import AirRelay

@Test func hookRoundTrip() async throws {
    let mac = RelayPairing(), phone = RelayPairing(), owner = UUID().uuidString
    let sender = try mac.pair(with: phone.code, ownerId: owner)
    let recipient = try phone.pair(with: mac.code, ownerId: owner)
    let hook = #"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"README.md"}}"#
    for allow in [false, true] {
        let decision = try await AirRelay.request(Data(hook.utf8), channel: sender) { envelope in
            let wire = try JSONEncoder().encode(envelope)
            #expect(!String(decoding: wire, as: UTF8.self).contains("README.md"))
            let delivered = try JSONDecoder().decode(RelayEnvelope.self, from: wire)
            let prompt = try recipient.open(delivered)
            #expect(prompt.id == envelope.id)
            #expect(prompt.content == hook)
            #expect((0...101).contains(prompt.expiresAt.timeIntervalSinceNow))
            return try recipient.decision(for: delivered, allow: allow)
        }
        #expect(decision == allow)
    }
    await #expect(throws: RelayError.self) {
        try await AirRelay.request(Data("{}".utf8), channel: sender) { _ in
            Issue.record("Unexpected dispatch")
            return Data()
        }
    }
}
