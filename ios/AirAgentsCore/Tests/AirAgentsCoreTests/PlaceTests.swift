import AirAgentsCore
import Testing

@Test func privatePlaceDepartureRequiresAccurateExitAndAllowsReturn() {
    var visit = Arrival()
    #expect((visit.update(distance: 20, accuracy: 10, speed: 0, at: 0)) == true)
    #expect(visit.inside)
    _ = visit.update(distance: 130, accuracy: 100, speed: 1, at: 1)
    #expect(visit.inside)
    _ = visit.update(distance: 120, accuracy: 10, speed: 1, at: 2)
    #expect(visit.inside)
    _ = visit.update(distance: 121, accuracy: 10, speed: 1, at: 3)
    #expect(!visit.inside)
    #expect((visit.update(distance: 60, accuracy: 10, speed: 0, at: 4)) == true)
    #expect((!visit.update(distance: 60, accuracy: 10, speed: 0, at: 5)) == true)
}
