import Foundation

public struct Location: Codable, Sendable, Equatable {
    public let latitude, longitude: Double
    public init(_ latitude: Double, _ longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public func direction(to target: Location) -> (meters: Double, degrees: Double) {
        let start = latitude * .pi / 180, end = target.latitude * .pi / 180
        let delta = (target.longitude - longitude) * .pi / 180
        let a = pow(sin((end - start) / 2), 2) + cos(start) * cos(end) * pow(sin(delta / 2), 2)
        let angle = atan2(sin(delta) * cos(end), cos(start) * sin(end) - sin(start) * cos(end) * cos(delta))
        return (12_742_000 * asin(sqrt(min(1, a))), (angle * 180 / .pi + 360).truncatingRemainder(dividingBy: 360))
    }
}

public struct Arrival: Sendable {
    private var entered: TimeInterval?
    public private(set) var inside = false
    public init() {}
    public mutating func update(distance: Double, accuracy: Double, speed: Double, at now: TimeInterval) -> Bool {
        guard (0...80).contains(accuracy) else { entered = nil; return false }
        if distance > 120 { inside = false }
        guard distance <= 90 else { entered = nil; return false }
        if entered == nil { entered = now }
        guard !inside, (0..<0.4).contains(speed) || now - (entered ?? now) >= 30 else { return false }
        inside = true
        return true
    }
}

/// Require two distinct excursions from neutral with a return between them.
public struct HeadInput: Sendable {
    private var previous: (Gesture, Double)?
    private var neutral = false
    private var awaySince: Double?
    private var cooldown = 0.0
    public init() {}
    public mutating func sample(yaw: Double, pitch: Double, roll: Double, time: Double) -> Gesture? {
        guard time > cooldown else { return nil }
        if abs(yaw) > 0.8 {
            if awaySince == nil { awaySince = time }
            if let awaySince, time - awaySince >= 2 {
                self = HeadInput()
                return .lookAway
            }
        } else { awaySince = nil }
        if abs(yaw) < 0.16 && abs(pitch) < 0.13 && abs(roll) < 0.2 { neutral = true }
        guard neutral else { return nil }
        if abs(roll) > 0.5 {
            neutral = false
            previous = nil
            return .tilt
        }
        let gesture: Gesture
        if abs(pitch) > 0.26 && abs(yaw) < 0.17 { gesture = .doubleNod }
        else if abs(yaw) > 0.35 && abs(pitch) < 0.2 { gesture = .doubleShake }
        else { return nil }
        neutral = false
        if let previous, previous.0 == gesture, (0.15...1.05).contains(time - previous.1) {
            self.previous = nil
            cooldown = time + 1.2
            return gesture
        }
        previous = (gesture, time)
        return nil
    }
}

public struct Decision: Encodable, Sendable {
    public let argsHash, answer, surface: String
    public let deviceId, signature: String?

    public init?(argsHash: String, approve: Bool, surface: String, tier: Int, deviceId: String? = nil, signature: String? = nil) {
        guard (1...3).contains(tier), !argsHash.isEmpty else { return nil }
        if approve {
            guard ["button", "nod", "lockScreen"].contains(surface),
                  tier < 3 || (surface == "button" && deviceId?.isEmpty == false && signature?.isEmpty == false) else { return nil }
        } else if !["button", "voice", "shake", "lockScreen"].contains(surface) { return nil }
        self.argsHash = argsHash
        self.answer = approve ? "approved" : "denied"
        self.surface = surface
        self.deviceId = deviceId
        self.signature = signature
    }

    public static func message(id: String, argsHash: String, expiresAt: String) -> Data {
        Data(["airAgents.approval.v1", id, argsHash, "approved", expiresAt].joined(separator: "\n").utf8)
    }
}
