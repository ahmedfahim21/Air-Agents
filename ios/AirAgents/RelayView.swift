import LocalAuthentication
import RelayCore
import SwiftUI

/// Pair locally. Only public codes are exchanged, and the relay sees ciphertext.
struct RelayView: View {
    @Environment(Client.self) private var client
    let ownerId: String

    @State private var pairing = RelayPairing()
    @State private var macCode = ""
    @State private var channel: RelayChannel?
    @State private var loaded = false
    @State private var prompts: [Pending] = []
    @State private var errorText: String?
    @State private var pollingError: String?
    @State private var busy = false
    @Environment(\.scenePhase) private var phase

    private struct Pending: Identifiable {
        let envelope: RelayEnvelope
        let prompt: RelayPrompt
        var id: UUID { prompt.id }
    }

    var body: some View {
        List {
            if let problem = pollingError ?? errorText {
                Section { Text(problem).foregroundStyle(.secondary) }
            }
            if !loaded {
                Text("Checking pairing").redacted(reason: .placeholder)
            } else if let channel {
                Section {
                    Text(String(channel.id.prefix(16))).monospaced().textSelection(.enabled)
                } header: {
                    Text("Compare this fingerprint with your Mac")
                } footer: {
                    Text("Keep this screen open while waiting for a request. Only answer if both fingerprints match.")
                }
                if prompts.isEmpty {
                    Text("Waiting for a request from your Mac.").foregroundStyle(.secondary)
                }
                ForEach(prompts) { item in
                    Section {
                        Text(item.prompt.content.unicodeScalars.map { scalar in
                            scalar.properties.generalCategory == .format ? String(format: "\\u{%X}", scalar.value) : String(scalar)
                        }.joined())
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        Text(item.prompt.expiresAt, style: .timer).foregroundStyle(.secondary)
                        Button {
                            respond(to: item, channel: channel, allow: true)
                        } label: {
                            Text("Approve with Face ID").frame(maxWidth: .infinity, minHeight: 50)
                                .background(Color.black, in: Capsule()).foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        Button {
                            respond(to: item, channel: channel, allow: false)
                        } label: {
                            Text("Deny").frame(maxWidth: .infinity, minHeight: 50)
                                .background(Color(.systemGroupedBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    } header: {
                        Text("Allow this tool call on your Mac?")
                    }
                    .disabled(busy)
                }
                Button("Unpair this Mac") {
                    do {
                        try RelayChannel.forget(owner: ownerId)
                        pairing = RelayPairing()
                        self.channel = nil
                        pollingError = nil
                        prompts = []
                        errorText = nil
                    } catch { errorText = error.localizedDescription }
                }.disabled(busy)
            } else {
                Section {
                    Text(pairing.code).monospaced().textSelection(.enabled)
                    TextField("Mac code", text: $macCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Pair Mac") {
                        do {
                            let next = try pairing.pair(with: macCode, ownerId: ownerId)
                            try next.save(owner: ownerId)
                            channel = next
                            macCode = ""
                            errorText = nil
                        } catch { errorText = error.localizedDescription }
                    }.disabled(macCode.isEmpty)
                } header: {
                    Text("Pair a Mac")
                } footer: {
                    Text("Run air-relay pair on your Mac. Exchange the two public codes directly between devices. The account must match on both.")
                }
            }
        }
        .navigationTitle("Mac relay")
        .task {
            do {
                channel = try RelayChannel.load(owner: ownerId)
                loaded = true
            } catch { errorText = error.localizedDescription }
        }
        .task(id: phase == .active ? channel?.id : nil) {
            guard let channel, phase == .active else { return }
            while !Task.isCancelled {
                do {
                    let envelopes = try await service(channel).pending()
                    try Task.checkCancellation()
                    if !busy {
                        pollingError = nil
                        prompts = try envelopes.compactMap { envelope in
                            do {
                                return Pending(envelope: envelope, prompt: try channel.open(envelope))
                            } catch RelayError.expired { return nil }
                        }
                    }
                } catch {
                    if Task.isCancelled { return }
                    pollingError = error.localizedDescription
                    prompts = []
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private func service(_ channel: RelayChannel) async throws -> RelayAPI {
        let account = try await client.current()
        guard account.session.user.id == ownerId else { throw Issue("Account changed.") }
        return RelayAPI(api: account.api, token: account.session.accessToken, channel: channel)
    }

    private func respond(to item: Pending, channel: RelayChannel, allow: Bool) {
        guard !busy else { return }
        busy = true
        errorText = nil
        Task {
            defer { busy = false }
            do {
                if allow {
                    let approved = try await LAContext().evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                        localizedReason: "Allow this tool call on your paired Mac")
                    guard approved else { throw RelayError.invalid }
                }
                let data = try channel.decision(for: item.envelope, allow: allow)
                try await service(channel).answer(item.id, data: data)
                prompts.removeAll { $0.id == item.id }
            } catch { errorText = error.localizedDescription }
        }
    }
}
