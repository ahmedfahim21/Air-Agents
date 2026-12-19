import Testing
import Foundation
import AirAgentsCore

@Test func approvalPolicy() throws {
    #expect(Decision(argsHash: "h", approve: true, surface: "voice", tier: 2) == nil)
    #expect(Decision(argsHash: "h", approve: true, surface: "nod", tier: 3) == nil)
    #expect(Decision(argsHash: "h", approve: true, surface: "button", tier: 3) == nil)
    let d = try #require(Decision(argsHash: "h", approve: true, surface: "button", tier: 3, deviceId: "d", signature: "s"))
    let json = try JSONDecoder().decode([String:String].self, from: JSONEncoder().encode(d))
    #expect(json == ["argsHash":"h","answer":"approved","surface":"button","deviceId":"d","signature":"s"])
    #expect(Decision.message(id: "a", argsHash: "b", expiresAt: "c") == Data("airAgents.approval.v1\na\nb\napproved\nc".utf8))
    #expect(Decision(argsHash: "h", approve: false, surface: "voice", tier: 3)?.answer == "denied")
}

@Test func arrivalHysteresis() {
    var state = Arrival()
    #expect((!state.update(distance: 60, accuracy: 10, speed: 2, at: 1)) == true)
    #expect((!state.update(distance: 60, accuracy: 10, speed: 2, at: 30)) == true)
    #expect((state.update(distance: 60, accuracy: 10, speed: 2, at: 31)) == true)
    #expect((!state.update(distance: 100, accuracy: 10, speed: 2, at: 32)) == true)
    #expect((!state.update(distance: 60, accuracy: 10, speed: 0, at: 33)) == true)
    #expect((!state.update(distance: 125, accuracy: 10, speed: 2, at: 34)) == true)
    #expect((!state.update(distance: 50, accuracy: 200, speed: 0, at: 35)) == true)
    #expect((state.update(distance: 50, accuracy: 10, speed: 0, at: 36)) == true)
    let route = Location(0,179).direction(to: Location(0,-179))
    #expect(abs(route.meters - 222390) < 1)
    #expect(route.degrees == 90)
}

@Test func twoExcursionsWithReturn() {
    var input = HeadInput()
    let results = [0.0, 0.4, 0.4, 0, 0.4, 0, 0.4, 0, 0.4].enumerated().compactMap {
        input.sample(yaw: 0, pitch: $0.element, roll: 0, time: 1 + Double($0.offset) / 10)
    }
    #expect(results == [.doubleNod])
}

@Test func unrecognizedToolsRequireFaceID() {
    #expect(ToolPolicy.minimumTier("GMAIL_FETCH_EMAILS") == 1)
    #expect(ToolPolicy.minimumTier("GMAIL_CREATE_DRAFT") == 2)
    #expect(ToolPolicy.minimumTier("GMAIL_SEND_EMAIL") == 3)
    #expect(ToolPolicy.minimumTier("other") == 3)
}
