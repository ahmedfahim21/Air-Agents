import SwiftUI
import AirAgentsCore

struct Conversation: View {
    let bot: Bot
    @Environment(Model.self) var model
    @Environment(Client.self) var client
    @Environment(Sound.self) var sound
    @Environment(\.dismiss) var dismiss
    @State private var runs = [Run]()
    @State private var loaded = false
    @State private var draft = ""
    @State private var failure: String?
    @State private var reviewing: Approval?
    @State private var version = 0
    @State private var speakRun: String?
    private var path: String { "bots/\(bot.id)" }
    private var style: Appearance { model.preferences.style(bot.id) }

    var body: some View {
        NavigationStack {
            List {
                if !loaded { Skeleton() }
                if let failure {
                    Text(failure)
                    Button("Retry") { version += 1 }
                }
                ForEach(runs) { run in
                    Section {
                        Text(run.prompt).frame(maxWidth:.infinity,alignment:.trailing)
                        if !run.reply.isEmpty && (!run.active || model.preferences.captions != false) {
                            Text(run.reply).textSelection(.enabled)
                            Button("Read aloud",systemImage:"speaker.wave.2") { sound.say(run.reply,style:style) }
                        }
                        ForEach(run.events ?? []) { event in
                            if let message = event.message { Text(message).foregroundStyle(.secondary) }
                            if let question = event.question, run.status == "waiting",
                                run.events?.contains(where: { $0.questionId == question.id }) != true {
                                Text(question.question)
                                if question.action == nil {
                                    AnswerQuestion(question: question) { choices in
                                        _ = try await client.data(path + "/runs/\(run.id)/questions/\(question.id)","POST",["choices":choices])
                                        version += 1
                                    }
                                }
                            }
                        }
                        if run.status == "waiting" || run.active {
                            AsyncButton("Cancel run") {
                                _ = try await client.data(path + "/runs/\(run.id)/cancel","POST")
                                version += 1
                            }
                        }
                    } footer: { Text(run.status.capitalized) }
                }
            }.defaultScrollAnchor(.bottom)
            .safeAreaInset(edge: .bottom) { composer }
            .navigationTitle(bot.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("End") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { NavigationLink("Apps") { Connections() } }
            }
            .sheet(item:$reviewing) { item in NavigationStack { ReviewScreen(item:item) } }
            .task(id: version) { await listen() }
            .onAppear { draft = model.draft; model.draft = ""; sound.gesture = nil }
            .onDisappear { sound.stopRecording(); sound.silence() }
            .onChange(of:sound.transcript) { if sound.recording && reviewing == nil { draft = sound.transcript } }
            .onChange(of:sound.gesture) {
                guard let input = sound.gesture, reviewing == nil else { return }
                sound.gesture = nil
                switch input {
                case .tilt: sound.repeatLast()
                case .lookAway: dismiss()
                case .doubleNod:
                    if let item = model.requests.first(where: { $0.botId == bot.id }) { reviewing = item }
                    else if !sound.recording { Task { await client.report { try await sound.dictate() } } }
                default: break
                }
            }
        }
    }

    private var composer: some View {
        VStack {
            ForEach(model.requests.filter { $0.botId == bot.id }) { item in
                Button { sound.stopRecording(); reviewing = item } label: { RequestRow(item:item) }
            }
            HStack {
                AsyncButton(sound.recording ? "Stop" : "Speak") {
                    if sound.recording { sound.stopRecording() } else { try await sound.dictate() }
                }
                TextField("Message", text:$draft, axis:.vertical).lineLimit(1...5).textFieldStyle(.roundedBorder)
                AsyncButton("Send") {
                    sound.stopRecording()
                    let prompt = draft
                    let run: Run = try await client.get(path + "/runs","POST",["prompt":prompt])
                    if draft == prompt { draft = "" }
                    speakRun = run.id
                    version += 1
                }.disabled(!loaded || draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.padding().background(.regularMaterial)
    }

    private func listen() async {
        failure = nil
        do {
            repeat {
                let history: History = try await client.get(path + "/history")
                try Task.checkCancellation()
                runs = history.runs
                loaded = true
                if let run = runs.first(where: \.active) {
                    try await client.events(path + "/runs/\(run.id)/events", after: run.events?.last?.id ?? 0) { event in
                        guard let index = runs.firstIndex(where: { $0.id == run.id }) else { return }
                        runs[index].events?.append(event)
                        if let status = event.status { runs[index].status = status }
                    }
                }
                if let completed = runs.first(where: { $0.id == speakRun && $0.status == "completed" }) {
                    if model.preferences.speakReplies == true { sound.say(completed.reply,style:style) }
                    speakRun = nil
                }
                try await Task.sleep(for:.seconds(runs.contains(where: { $0.active || $0.status == "waiting" }) ? 2 : 12))
            } while !Task.isCancelled
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

private struct AnswerQuestion: View {
    let question: Question
    let send: ([String]) async throws -> Void
    @State private var selected = Set<String>()
    var body: some View {
        ForEach(question.options,id:\.self) { option in
            Button {
                if !question.multiple { selected = [option] }
                else if !selected.insert(option).inserted { selected.remove(option) }
            } label: { Label(option, systemImage: selected.contains(option) ? "checkmark.circle.fill" : "circle") }
        }
        AsyncButton("Reply") { try await send(question.options.filter { selected.contains($0) }) }.disabled(selected.isEmpty)
    }
}
