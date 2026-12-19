import CryptoKit
import LocalAuthentication
import DeviceCheck
import SwiftUI
import AirAgentsCore

struct Phone: Codable {
    let id: String
    let wrappedKey: Data

    func sign(_ data: Data) throws -> String {
        let context = LAContext()
        context.localizedReason = "Confirm this Air Agents request"
        var failure: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &failure),
              context.biometryType == .faceID else { throw Issue("Face ID is required.") }
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: wrappedKey, authenticationContext: context)
        return try key.signature(for: data).derRepresentation.base64EncodedString()
    }
}

@MainActor extension Client {
    func phoneKey() throws -> String {
        guard let account else { throw Issue("Sign in to continue.") }
        return "device.\(account.session.user.id)"
    }
    func phone() throws -> Phone {
        guard let phone = try Vault.read(phoneKey(), as: Phone.self) else { throw Issue("Enroll this iPhone in Settings first.") }
        return phone
    }
    func decide(_ item: Approval, approve: Bool, surface: String) async throws {
        var id: String?
        var signature: String?
        guard !approve || item.tier >= ToolPolicy.minimumTier(item.tool) else {
            throw Issue("The tool policy changed. Refresh before approving.")
        }
        if approve && item.tier == 3 {
            guard surface == "button" else { throw Issue("Use the Face ID button.") }
            let phone = try phone()
            id = phone.id
            signature = try phone.sign(Decision.message(id: item.id, argsHash: item.argsHash, expiresAt: item.expiresAt))
        }
        guard let body = Decision(argsHash: item.argsHash, approve: approve, surface: surface, tier: item.tier,
                                  deviceId: id, signature: signature) else { throw Issue("This action requires another approval method.") }
        _ = try await data("approvals/\(item.id)", "POST", body)
    }
}

private struct Enrollment {
    let key: SecureEnclave.P256.Signing.PrivateKey
    let challenge: String
    var publicKey: String { key.publicKey.x963Representation.base64EncodedString() }
    var code: String { challenge + ":" + publicKey }
    static func message(_ code: String) -> Data {
        Data(("airAgents.enroll.v1\n" + code.replacingOccurrences(of: ":", with: "\n")).utf8)
    }
}

struct DevicesView: View {
    @Environment(Client.self) private var client
    @State private var devices = [Device]()
    @State private var enrollment: Enrollment?
    @State private var voucher = ""
    @State private var other = ""
    @State private var signed = ""
    @State private var own: String?
    @State private var loaded = false

    var body: some View {
        Form {
            Section("Trusted devices") {
                ForEach(devices) { device in
                    LabeledContent(device.name, value: own == device.id ? "This device" : String(device.id.prefix(8)))
                        .swipeActions {
                            if devices.count > 1 {
                                AsyncButton("Revoke") {
                                    _ = try await client.data("devices/\(device.id)", "DELETE")
                                    if device.id == own { try Vault.delete(client.phoneKey()) }
                                    try await load()
                                }
                            }
                        }
                }
            }
            if devices.count == 1 {
                Text("Add a second trusted iPhone as a backup before revoking your last device.")
                    .foregroundStyle(.secondary)
            }
            if loaded && own == nil {
                Section("Enroll with Face ID") {
                    if let enrollment {
                        Text("On a trusted device, open Devices and sign this exact code.")
                        Text(enrollment.code).font(.footnote.monospaced()).textSelection(.enabled)
                        TextField("Signed response", text: $voucher, axis: .vertical).autocorrectionDisabled().textInputAutocapitalization(.never)
                        DisclosureGroup("Lost all trusted devices?") {
                            Text("After independent identity verification, ask the project administrator to authorize this exact code within five minutes. Recovery revokes all previous phones.")
                            AsyncButton("Finish authorized recovery") { try await register(enrollment, recovery: true) }
                        }
                        AsyncButton("Start over") { self.enrollment = nil; voucher = "" }
                        AsyncButton("Finish enrollment") { try await register(enrollment) }.disabled(voucher.isEmpty)
                    } else {
                        AsyncButton("Enroll this iPhone") {
                            struct Challenge: Decodable { let challenge: String }
                            let result: Challenge = try await client.get("devices/challenge", "POST", [String:String]())
                            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                        [.privateKeyUsage, .biometryCurrentSet], nil) else { throw Issue("Face ID unavailable.") }
                            let pending = Enrollment(key: try SecureEnclave.P256.Signing.PrivateKey(accessControl: access), challenge: result.challenge)
                            if devices.isEmpty { try await register(pending) }
                            else { enrollment = pending }
                        }
                    }
                }
            } else if own != nil {
                Section("Trust another iPhone") {
                    Text("Only sign a code copied from your own iPhone. It will be able to approve actions on your accounts.")
                    TextField("Enrollment code", text: $other, axis: .vertical).autocorrectionDisabled().textInputAutocapitalization(.never)
                        .onChange(of: other) { signed = "" }
                    AsyncButton("Sign with Face ID") {
                        let parts = other.components(separatedBy: ":")
                        guard parts.count == 2, UUID(uuidString: parts[0]) != nil, Data(base64Encoded: parts[1])?.count == 65 else { throw Issue("Invalid enrollment code.") }
                        let phone = try client.phone()
                        signed = phone.id + ":" + (try phone.sign(Enrollment.message(other)))
                    }.disabled(other.isEmpty)
                    if !signed.isEmpty { Text(signed).font(.footnote.monospaced()).textSelection(.enabled) }
                }
            }
        }
        .navigationTitle("Devices")
        .task { await client.report { try await load() } }
    }

    private func register(_ pending: Enrollment, recovery: Bool = false) async throws {
        let attester = DCAppAttestService.shared
        guard attester.isSupported else { throw Issue("App Attest requires a supported physical device.") }
        let id = try await attester.generateKey()
        let proof = try await attester.attestKey(id, clientDataHash: Data(SHA256.hash(data: Enrollment.message(pending.code))))
        var body = ["challenge": pending.challenge, "keyId": id, "attestation": proof.base64EncodedString(),
                    "name": UIDevice.current.name, "publicKey": pending.publicKey]
        if !devices.isEmpty && !recovery {
            let parts = voucher.components(separatedBy: ":")
            guard parts.count == 2 else { throw Issue("Invalid signed response.") }
            body["voucherId"] = parts[0]
            body["voucherSignature"] = parts[1]
        }
        let result: ObjectID = try await client.get("devices", "POST", body)
        try Vault.save(client.phoneKey(), Phone(id: result.id, wrappedKey: pending.key.dataRepresentation))
        enrollment = nil
        voucher = ""
        try await load()
    }

    private func load() async throws {
        let fetched: [Device] = try await client.get("devices")
        devices = fetched.filter { $0.revokedAt == nil }
        let local = try Vault.read(client.phoneKey(), as: Phone.self)
        own = devices.first { $0.id == local?.id }?.id
        loaded = true
    }
}
