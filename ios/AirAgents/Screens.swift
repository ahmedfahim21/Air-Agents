import SwiftUI
import AVFoundation
import AirAgentsCore

@MainActor @Observable final class Model {
    var bots = [Bot]()
    var requests = [Approval]()
    var activity = [Approval]()
    var preferences = Preferences()
    var loaded = false
    var reviewing: Approval?
    var spokenRequest: String?
    var lockRequest: String?
    var conversation: Bot?
    var draft = ""

    func reload(_ client: Client) async throws {
        let bots: [Bot] = try await client.get("bots")
        let prefs: Preferences = try await client.get("preferences")
        self.bots = bots
        preferences = prefs
        loaded = true
    }
    func refresh(_ client: Client) async throws {
        requests = try await client.get("approvals")
        activity = try await client.get("activity")
        if let reviewing, !requests.contains(where: { $0.id == reviewing.id }) { self.reviewing = nil }
    }
    func save(_ preferences: Preferences, _ client: Client) async throws {
        self.preferences = try await client.get("preferences", "PUT", preferences)
    }
}

struct Face: View {
    let style: Appearance
    var focused = false
    private let palette = [0x36D1DC,0xFF8A5B,0xA78BFA,0x4ADE80,0xF472B6,0xFACC15,0x60A5FA,0xF87171]
    var body: some View {
        let rgb = palette[min(7, max(0, style.color))]
        let color = Color(red: Double(rgb >> 16)/255, green: Double(rgb >> 8 & 255)/255, blue: Double(rgb & 255)/255)
        let icon = ["circle.fill","hexagon.fill","squareshape.fill","capsule.fill","drop.fill"][min(4,max(0,style.shape))]
        Image(systemName: icon).resizable().scaledToFit().foregroundStyle(color.gradient)
            .overlay {
                HStack(spacing: 5) { ForEach(0..<2) { _ in Capsule().fill(.black).frame(width: 3, height: focused ? 9 : 6) } }
                    .offset(y: style.shape == 4 ? 4 : 0)
            }
            .frame(width: 44,height: 44).accessibilityHidden(true)
    }
}
struct Skeleton: View {
    var body: some View {
        ForEach(0..<4) { _ in
            Label("Loading your agents", systemImage: "circle.fill").frame(minHeight: 48)
        }.redacted(reason: .placeholder).accessibilityHidden(true)
    }
}

struct Home: View {
    let account: Credentials
    @Environment(Client.self) var client
    @Environment(Push.self) var push
    @Environment(\.scenePhase) var phase
    @State private var model = Model()
    @State private var sound = Sound()
    @State private var tab = 0
    @State private var trouble: String?
    @State private var settings = false
    @State private var relay = false
    @State private var focused: String?
    @State private var knockUntil = Date.distantPast

    var body: some View {
        TabView(selection: $tab) {
            Tab("With me", systemImage: "eye", value: 0) {
                withMe
            }.badge(model.requests.count)
            Tab("Places", systemImage: "map", value: 1) { PlacesView() }
            Tab("Activity", systemImage: "list.bullet", value: 2) {
                NavigationStack {
                    List {
                        if !model.loaded { Skeleton() }
                        else if model.activity.isEmpty { Text("Your agents’ actions will appear here.").foregroundStyle(.secondary) }
                        ForEach(model.activity) { item in
                            NavigationLink { ReviewScreen(item: item, history: true) } label: { RequestRow(item: item) }
                        }
                    }.navigationTitle("Activity").refreshable { await client.report { try await model.refresh(client) } }
                }
            }
            Tab("Agents", systemImage: "square.grid.2x2", value: 3) { AgentsView() }
        }
        .sheet(isPresented: $relay) {
            NavigationStack { RelayView(ownerId: account.session.user.id) }
        }
        .sheet(isPresented: $settings) { SettingsView(account: account) }
        .sheet(item: $model.conversation) { bot in Conversation(bot: bot) }
        .sheet(item: $model.reviewing) { item in NavigationStack { ReviewScreen(item: item) } }
        .modifier(PlaceMonitor(ownerId: account.session.user.id))
        .environment(model).environment(sound)
        .onOpenURL { if $0.host == "review" { push.selected = $0.lastPathComponent } }
        .onChange(of: push.selected) { openPush() }
        .task(id: push.denied) {
            guard let id = push.denied else { return }
            defer { push.denied = nil }
            await client.report {
                let requests: [Approval] = try await client.get("approvals")
                guard let item = requests.first(where: { $0.id == id }) else { throw Issue("This request is no longer pending.") }
                try await client.decide(item, approve: false, surface: "lockScreen")
                try await update()
            }
        }
        .task(id: push.token) {
            if let token = push.token { await client.report { _ = try await client.data("notifications","POST",["token":token]) } }
        }
        .onChange(of: push.failure) { client.error = push.failure }
        .onChange(of: sound.error) { client.error = sound.error }
        .onChange(of: model.preferences.gestures) { sound.startMotion(model.preferences.gestures == true) }
        .task(id: phase) {
            guard phase == .active else { sound.startMotion(false); return }
            sound.startMotion(model.preferences.gestures == true)
            do { try await load() } catch { if !Task.isCancelled { trouble = error.localizedDescription } }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(8))
                    try await update()
                } catch {
                    if !Task.isCancelled { trouble = error.localizedDescription }
                }
            }
        }
        .onDisappear { sound.startMotion(false); sound.stopRecording(); sound.silence() }
        .onChange(of: sound.yaw) {
            guard idle else { return }
            focused = model.bots.first { abs(model.preferences.style($0.id).angle - sound.yaw) < 12 }?.id
            if let focused, let first = model.requests.first, first.botId == focused, knockUntil > .now {
                model.spokenRequest = first.id
                model.reviewing = first
                knockUntil = .distantPast
            }
        }
        .onChange(of: sound.gesture) {
            guard idle, let gesture = sound.gesture else { return }
            sound.gesture = nil
            if gesture == .doubleNod {
                if knockUntil > .now {
                    model.spokenRequest = model.requests.first?.id
                    model.reviewing = model.requests.first
                    knockUntil = .distantPast
                }
                else { model.conversation = model.bots.first { $0.id == focused } }
            } else if gesture == .tilt { sound.repeatLast() }
        }
    }
    private var withMe: some View {
                NavigationStack {
                    List {
                        if let trouble {
                            Text(trouble)
                            AsyncButton("Retry") { try await load() }
                        }
                        if !model.requests.isEmpty {
                            Section("Waiting on you") {
                                ForEach(model.requests) { request in
                                    Button { model.reviewing = request } label: { RequestRow(item: request) }
                                }
                            }
                        }
                        if !model.loaded { Skeleton() }
                        else if model.bots.isEmpty {
                            ContentUnavailableView("Your agents will sit around you here.",systemImage: "person.wave.2")
                            Button("Add an agent") { tab = 3 }
                        } else {
                            Section("Around you") {
                                ForEach(model.bots) { bot in
                                    let style = model.preferences.style(bot.id)
                                    Button { model.conversation = bot } label: {
                                        HStack {
                                            Face(style: style, focused: focused == bot.id)
                                            VStack(alignment: .leading) {
                                                Text(bot.name)
                                                if let latest = bot.lastMessage { Text(latest).lineLimit(1).foregroundStyle(.secondary) }
                                            }
                                            Spacer()
                                            Text("\(Int(style.angle))°").foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            if !briefing.isEmpty {
                                Button("Play briefing") { sound.briefing(briefing) }
                                Button("Stop audio") { sound.silence() }
                            }
                        }
                    }.navigationTitle("With me")
                        .refreshable { await client.report { try await load() } }
                        .toolbar { Button("Settings",systemImage: "person.crop.circle") { settings = true } }
                }
    }
    private var idle: Bool { tab == 0 && !settings && !relay && model.conversation == nil && model.reviewing == nil }
    private var briefing: [(String, Appearance)] {
        var lines: [(String, Appearance)] = []
        var remaining = 240
        func add(_ id: String, _ line: String) {
            guard remaining > 15 else { return }
            let summary = String(line.prefix(min(100, remaining)))
            remaining -= summary.count
            lines.append((summary, model.preferences.style(id)))
        }
        for item in model.requests { add(item.botId, item.agentName + ". " + item.summary) }
        for bot in model.bots {
            if let preview = bot.lastMessage { add(bot.id,bot.name + ". " + preview) }
        }
        return lines
    }
    private func openPush() {
        if push.selected == "MAC_RELAY" { relay = true; push.selected = nil; return }
        guard push.selected != nil else { return }
        tab = 0
        if let item = model.requests.first(where: { $0.id == push.selected }), idle {
            model.lockRequest = item.id
            model.reviewing = item
            push.selected = nil
        } else if push.selected != nil { tab = 0 }
    }
    private func load() async throws {
        try await model.reload(client)
        try await update()
        trouble = nil
    }
    private func update() async throws {
        let old = model.requests.map(\.id)
        try await model.refresh(client)
        openPush()
        if let item = model.requests.first, !old.contains(item.id), idle {
            knockUntil = Date.now.addingTimeInterval(5)
            sound.tone([660,880], angle: model.preferences.style(item.botId).angle)
        }
        try await push.sync(model.requests)
    }
}

struct RequestRow: View {
    @Environment(Model.self) var model
    let item: Approval
    var body: some View {
        HStack {
            Face(style: model.preferences.style(item.botId))
            VStack(alignment: .leading) {
                Text(item.agentName + " · " + item.status).foregroundStyle(.secondary).font(.footnote)
                Text(item.summary)
                if let detail = item.resultDetail { Text(detail).foregroundStyle(.secondary) }
            }
        }
    }
}

struct ReviewScreen: View {
    @Environment(Client.self) private var client
    @Environment(Model.self) private var model
    @Environment(Sound.self) private var sound
    @Environment(\.dismiss) private var dismiss
    let item: Approval
    var history = false
    @State private var details = ""
    @State private var seen = false
    @State private var submitting = false
    @State private var windowOpen = false
    @State private var playback = 0
    @AppStorage("spokenAnswers") private var answers = 0
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading,spacing: 16) {
                Face(style: model.preferences.style(item.botId))
                Text(item.summary).font(.title2)
                if windowOpen { Label("Listening for a gesture", systemImage:"ear").foregroundStyle(.secondary) }
                Text(item.tool).foregroundStyle(.secondary)
                Text(details).font(.callout.monospaced()).textSelection(.enabled)
                if !history && !details.isEmpty {
                    VStack(spacing: 12) {
                        if item.tier == 3 { Text("This change may affect others or cannot be undone.") }
                        AsyncButton(item.tier == 3 ? "Approve with Face ID" : "Approve") { try await answer(true, "button") }
                            .buttonStyle(CapsuleAction())
                        AsyncButton("Deny") { try await answer(false,"button") }.buttonStyle(CapsuleAction(primary:false))
                    }.onScrollVisibilityChange(threshold: 0.5) { if $0 { seen = true } }
                        .disabled(!seen || submitting)
                }
            }.padding()
        }
        .navigationTitle(item.agentName)
        .toolbar {
            Button("Read aloud", systemImage: "speaker.wave.2") { playback += 1 }.disabled(sound.recording)
            if !history {
                AsyncButton(sound.recording ? "Stop" : "Voice") {
                    if sound.recording { sound.stopRecording() } else { playback = 0; try await sound.dictate() }
                }
            }
        }
        .task {
            sound.gesture = nil
            await client.report { details = try item.details() }
            if model.spokenRequest == item.id { playback += 1 }
        }
        .task(id: playback) {
            guard playback != 0 else { return }
            await client.report { try await speakRequest() }
        }
        .onDisappear {
            model.spokenRequest = nil
            model.lockRequest = nil
            sound.stopRecording()
            sound.silence()
        }
        .onChange(of: sound.transcript) {
            guard !history, sound.recording else { return }
            switch sound.transcript.lowercased() {
            case "stop", "no": sound.stopRecording(); Task { await client.report { try await answer(false,"voice") } }
            case "repeat": sound.stopRecording(); playback += 1
            default: break
            }
        }
        .onChange(of: sound.gesture) {
            guard let gesture = sound.gesture else { return }
            sound.gesture = nil
            if gesture == .tilt { playback += 1 }
            guard !history && seen && windowOpen else { return }
            if gesture == .doubleNod && item.tier == 2 { Task { await client.report { try await answer(true,"nod") } } }
            if gesture == .doubleShake { Task { await client.report { try await answer(false,"shake") } } }
        }
    }
    private func speakRequest() async throws {
        let style = model.preferences.style(item.botId)
        var text = item.agentName + ". " + item.summary
        let listen = model.preferences.gestures == true && !history
        if listen && item.tier == 2 && answers < 5 { text += ". Nod twice to allow, shake twice to refuse." }
        if listen && item.tier == 3 { text += ". Use Face ID to approve." }
        defer { windowOpen = false }
        for _ in 0..<(listen ? 2 : 1) {
            try Task.checkCancellation()
            windowOpen = false
            sound.say(text,style:style)
            try await sound.waitUntilQuiet()
            if !listen { return }
            sound.tone([990],angle:style.angle,haptic:false)
            try await sound.waitUntilQuiet()
            windowOpen = true
            try await Task.sleep(for:.seconds(6))
        }
    }

    private func answer(_ yes: Bool, _ surface: String) async throws {
        guard !submitting, !history, seen || !yes else { return }
        submitting = true
        defer { submitting = false }
        let origin = model.lockRequest == item.id && surface == "button" && item.tier < 3 ? "lockScreen" : surface
        try await client.decide(item, approve: yes, surface: origin)
        if surface == "nod" || surface == "shake" { answers += 1 }
        dismiss()
        try await model.refresh(client)
    }
}
