import SwiftUI
import AVFoundation

struct SettingsView: View {
    let account: Credentials
    @Environment(Model.self) var model
    @Environment(Client.self) var client
    @Environment(Push.self) var push
    @Environment(\.dismiss) var dismiss
    @State private var prefs = Preferences()
    var body: some View {
        NavigationStack {
            Form {
                Section("Interaction") {
                    toggle("AirPods gestures", \.gestures, false)
                    toggle("Live captions", \.captions, true)
                    toggle("Speak replies", \.speakReplies, false)
                    AsyncButton("Save preferences") { try await model.save(prefs,client); dismiss() }
                }
                Section("Access") {
                    NavigationLink("Devices") { DevicesView() }
                    NavigationLink("Connected apps") { Connections() }
                    NavigationLink("Mac relay") {
                        RelayView(ownerId: account.session.user.id)
                    }
                    AsyncButton("Enable notifications") { try await push.enable() }
                }
                AsyncButton("Sign out") {
                    if let token = push.token {
                        _ = try await client.data("notifications","DELETE",["token":token])
                    }
                    try await push.sync([])
                    try client.logout()
                }
            }.navigationTitle("Settings").onAppear { prefs = model.preferences }
        }
    }
    private func toggle(_ title: String, _ path: WritableKeyPath<Preferences,Bool?>, _ initial: Bool) -> some View {
        Toggle(title, isOn: Binding(get: { prefs[keyPath:path] ?? initial }, set: { prefs[keyPath:path] = $0 }))
    }
}

struct AgentsView: View {
    @Environment(Model.self) var model
    @Environment(Client.self) var client
    var body: some View {
        NavigationStack {
            List {
                if !model.loaded { Skeleton() }
                ForEach(model.bots) { bot in
                    NavigationLink {
                        Editor(bot: bot)
                    } label: {
                        HStack {
                            Face(style: model.preferences.style(bot.id))
                            VStack(alignment: .leading) {
                                Text(bot.name)
                                Text(bot.instructions).lineLimit(2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                NavigationLink("Add an agent") { Editor(bot: nil) }
                NavigationLink("Connected apps") { Connections() }
            }.navigationTitle("Agents")
                .refreshable { await client.report { try await model.reload(client) } }
        }
    }
}

struct Editor: View {
    let bot: Bot?
    @Environment(Model.self) var model
    @Environment(Client.self) var client
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var instructions = ""
    @State private var style = Appearance.defaults(UUID().uuidString)
    @State private var saved: Bot?
    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                TextField("What should your agent do?", text: $instructions, axis: .vertical).lineLimit(3...10)
            }
            Section("Around you") {
                HStack { Spacer(); Face(style: style); Spacer() }
                Stepper("Colour \(style.color + 1)", value: $style.color, in: 0...7)
                Stepper("Shape \(style.shape + 1)", value: $style.shape, in: 0...4)
                Text("Direction · \(Int(style.angle))°")
                Slider(value: $style.angle, in: -180...180, step: 5)
                Picker("Voice", selection: $style.voice) {
                    Text("System").tag(nil as String?)
                    ForEach(AVSpeechSynthesisVoice.speechVoices(), id: \.identifier) {
                        Text("\($0.name) · \($0.language)").tag(Optional($0.identifier))
                    }
                }
            }
            if let bot {
                NavigationLink("Schedules") { Schedules(bot: bot) }
            }
            AsyncButton("Save") {
                let existing = saved ?? bot
                let updated: Bot = try await client.get(existing.map { "bots/\($0.id)" } ?? "bots",
                    existing == nil ? "POST" : "PATCH", ["name":name,"instructions":instructions])
                saved = updated
                var prefs = model.preferences
                var appearances = prefs.agents ?? [:]
                appearances[updated.id] = style
                prefs.agents = appearances
                try await model.save(prefs,client)
                try await model.reload(client)
                dismiss()
            }.buttonStyle(CapsuleAction()).disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.navigationTitle(bot?.name ?? "New agent")
            .task {
                if let bot {
                    name = bot.name
                    instructions = bot.instructions
                    style = model.preferences.style(bot.id)
                }
            }
    }
}

struct Schedules: View {
    let bot: Bot
    @Environment(Client.self) var client
    @State private var schedules: [Schedule]?
    @State private var prompt = ""
    @State private var cron = "0 9 * * 1-5"
    private var path: String { "bots/\(bot.id)/schedules" }
    var body: some View {
        Form {
            Section("Scheduled runs") {
                if let schedules {
                    ForEach(schedules) { schedule in
                        VStack(alignment: .leading) {
                            Text(schedule.prompt)
                            Text(schedule.cron + " · " + schedule.timezone).font(.footnote).foregroundStyle(.secondary)
                            AsyncButton(schedule.enabled ? "Pause" : "Resume") {
                                _ = try await client.data(path + "/" + schedule.id,"PATCH",["enabled":!schedule.enabled])
                                try await reload()
                            }
                        }.swipeActions {
                            AsyncButton("Delete") {
                                _ = try await client.data(path + "/" + schedule.id,"DELETE")
                                try await reload()
                            }
                        }
                    }
                } else { Skeleton() }
            }
            Section("New schedule · \(TimeZone.current.identifier)") {
                TextField("Prompt", text: $prompt, axis: .vertical)
                TextField("Cron expression", text: $cron)
                AsyncButton("Add schedule") {
                    _ = try await client.data(path,"POST",["prompt":prompt,"cron":cron,"timezone":TimeZone.current.identifier])
                    prompt = ""
                    try await reload()
                }.disabled(prompt.isEmpty || cron.isEmpty)
            }
        }.navigationTitle("Schedules").task { await client.report { try await reload() } }
    }
    private func reload() async throws { schedules = try await client.get(path) as [Schedule] }
}

struct Connections: View {
    @Environment(Client.self) var client
    @Environment(\.openURL) var open
    @Environment(\.scenePhase) var phase
    @State private var integrations = [Integration]()
    @State private var connections = [Connection]()
    @State private var search = ""
    @State private var loaded = false
    var body: some View {
        List {
            if !loaded { Skeleton() }
            Section("Your accounts") {
                ForEach(connections.filter { $0.status != "revoked" }) { connection in
                    VStack(alignment: .leading) {
                        Text(connection.app + " · " + connection.status)
                        if let link = connection.connectLink, link.scheme == "https" { Link("Finish connecting",destination:link) }
                    }.swipeActions {
                        AsyncButton("Disconnect") {
                            _ = try await client.data("connections/\(connection.id)/revoke","POST", [String:String]())
                            try await reload()
                        }
                    }
                }
            }
            Section("Add account") {
                ForEach(integrations.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { app in
                    AsyncButton(app.name) {
                        let result: Connection = try await client.get("connections/connect","POST",["app":app.slug])
                        if let link = result.connectLink, link.scheme == "https" { open(link) }
                        try await reload()
                    }.disabled(connections.contains { $0.app == app.slug && $0.status == "connected" })
                }
            }
        }.searchable(text: $search).navigationTitle("Connected apps")
            .task(id: phase) { if phase == .active { await client.report { try await reload() } } }
            .refreshable { await client.report { try await reload() } }
    }
    private func reload() async throws {
        connections = try await client.get("connections")
        integrations = try await client.get("connections/apps")
        loaded = true
    }
}
