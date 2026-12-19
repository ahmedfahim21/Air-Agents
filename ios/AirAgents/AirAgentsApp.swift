import SwiftUI
import AirAgentsCore

@main
struct AirAgentsApp: App {
    @UIApplicationDelegateAdaptor(Push.self) var push
    @State private var client = Client()
    var body: some Scene {
        WindowGroup {
            Group {
                if let account = client.account {
                    Home(account: account).id(account.session.user.id)
                } else { Login() }
            }
            .task { client.restore() }
            .environment(client).environment(push)
            .preferredColorScheme(.light).tint(.black).fontWeight(.regular)
            .alert("Air Agents", isPresented: Binding(get: { client.error != nil }, set: { if !$0 { client.error = nil } })) {
                Button("OK") {}
            } message: { Text(client.error ?? "") }
        }
    }
}

@MainActor extension Client {
    func report(_ action: () async throws -> Void) async {
        do { try await action() }
        catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

struct AsyncButton: View {
    let title: String
    let action: () async throws -> Void
    @State private var busy = false
    @State private var failure: String?
    init(_ title: String, action: @escaping () async throws -> Void) { self.title = title; self.action = action }
    var body: some View {
        Button {
            busy = true
            Task {
                defer { busy = false }
                do { try await action() } catch { failure = error.localizedDescription }
            }
        } label: { if busy { ProgressView() } else { Text(title) } }
        .disabled(busy)
        .alert("Couldn’t finish", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") {}
        } message: { Text(failure ?? "") }
    }
}

struct CapsuleAction: ButtonStyle {
    var primary = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(maxWidth: .infinity).frame(height: 50)
            .foregroundStyle(primary ? .white : .black)
            .background(primary ? Color.black : Color(.systemGray5), in: Capsule())
            .opacity(!enabled ? 0.35 : configuration.isPressed ? 0.7 : 1)
    }
}

struct Login: View {
    @Environment(Client.self) private var client
    @State private var project = ""
    @State private var key = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Connect your agents").font(.title)
                    Text("Sign in to the same Supabase project as Bindu. Your setup is saved in Keychain.").foregroundStyle(.secondary)
                }
                Section {
                    TextField("Supabase project URL", text: $project).keyboardType(.URL)
                    SecureField("Publishable key", text: $key)
                }.textInputAutocapitalization(.never).autocorrectionDisabled()
                AsyncButton("Continue with Google") { try await client.login(project, key: key) }
                    .buttonStyle(CapsuleAction()).disabled(project.isEmpty || key.isEmpty).listRowBackground(Color.clear)
            }.navigationTitle("Air Agents")
        }
    }
}
