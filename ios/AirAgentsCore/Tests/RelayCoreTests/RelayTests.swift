#if canImport(CryptoKit) && canImport(Security)
import Foundation
import RelayCore
import Testing

@Test func pairedDecisionBindsToExactRequestAndAccount() throws {
    let mac = RelayPairing(), phone = RelayPairing(), owner = UUID().uuidString
    let sender = try mac.pair(with: phone.code, ownerId: owner)
    let recipient = try phone.pair(with: mac.code, ownerId: owner.lowercased())
    #expect(sender.id == recipient.id)
    let prompt = RelayPrompt(content: "Read calendar", expiresAt: Date().addingTimeInterval(100))
    let envelope = try sender.seal(prompt)
    let opened = try recipient.open(envelope)
    #expect(opened.id == prompt.id)
    #expect(opened.content == prompt.content)
    #expect(abs(opened.expiresAt.timeIntervalSince(prompt.expiresAt)) < 0.001)
    let answer = try recipient.decision(for: envelope, allow: true)
    #expect(try sender.approved(answer, for: envelope))
    let denied = try recipient.decision(for: envelope, allow: false)
    #expect(try !sender.approved(denied, for: envelope))
    let other = try sender.seal(.init(id: prompt.id, content: "Send email", expiresAt: prompt.expiresAt))
    #expect(throws: (any Error).self) { try sender.approved(answer, for: other) }
    let stranger = try mac.pair(with: phone.code, ownerId: UUID().uuidString)
    #expect(throws: (any Error).self) { try stranger.open(envelope) }
    let expired = try sender.seal(.init(content: "stale", expiresAt: .distantPast))
    #expect(throws: RelayError.self) { try recipient.decision(for: expired, allow: true) }
}
#endif
