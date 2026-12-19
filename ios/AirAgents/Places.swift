import SwiftUI
import CoreLocation
import MapKit
import UserNotifications
import AirAgentsCore

private struct Pin: Identifiable, Codable {
    var id = UUID().uuidString
    var name, description, botId: String
    var location: Location
}

private struct PublicPlace: Decodable, Identifiable {
    let id, name, description, instructions: String
    let latitude, longitude: Double
    let mine: Bool
    var location: Location { Location(latitude, longitude) }
}

private extension Location {
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

/// Location stays local. Monitor region boundaries and take short, accurate samples on entry.
@MainActor @Observable private final class Locator: NSObject, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var key = ""
    private var arrivals = [String: Arrival]()
    private var looking = false
    private var probe: Task<Void, Never>?
    var pins = [Pin]()
    var catalog = [PublicPlace]() {
        didSet { updatePublicRegions() }
    }
    private(set) var publicAlerts = false
    var publicMode = "off" {
        didSet { updatePublicRegions(); monitor() }
    }
    private var publicRegions = [String:Location]()
    private var lastSelection: Location?
    var speakingAt: Pin? {
        didSet {
            guard !looking else { return }
            if speakingAt != nil {
                manager.startUpdatingLocation()
            } else if probe == nil {
                manager.stopUpdatingLocation()
            }
        }
    }
    var departed: Pin?
    var current: Location?
    var accuracy = Double.infinity
    var heading: Double?
    var failure: String?
    var nearby: String?
    var arrival: Pin?
    var status: CLAuthorizationStatus { manager.authorizationStatus }

    func start(owner: String) throws {
        key = "places." + owner
        pins = try Vault.read(key, as: [Pin].self) ?? []
        publicAlerts = try Vault.read(key + ".alerts", as: Bool.self) ?? false
        publicRegions = try Vault.read(key + ".regions", as: [String:Location].self) ?? [:]
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.delegate = self
        monitor()
    }

    func save(_ next: [Pin]) throws {
        guard !key.isEmpty else { throw Issue("Private places unavailable.") }
        try Vault.save(key, next)
        pins = next
        monitor()
        if next.count == 1 && status == .authorizedWhenInUse { manager.requestAlwaysAuthorization() }
    }

    func enablePublicAlerts(_ enabled: Bool) throws {
        try Vault.save(key + ".alerts", enabled)
        publicAlerts = enabled
        if !enabled {
            publicRegions = [:]
            monitor()
            try Vault.delete(key + ".regions")
        } else {
            updatePublicRegions()
        }
    }

    // Pick the nearest public spots locally. Do not send coordinates to discover them.
    private func updatePublicRegions() {
        guard publicAlerts, publicMode != "off", let current, accuracy <= 80 else { return }
        lastSelection = current
        let candidates = catalog.filter { !$0.mine }.map { spot in
            (spot, current.direction(to: spot.location).meters)
        }.filter { $0.1 <= 5000 }.sorted { $0.1 < $1.1 }
        let next = Dictionary(uniqueKeysWithValues: candidates.prefix(20).map { ("air.public." + $0.0.id, $0.0.location) })
        guard next != publicRegions else { return }
        publicRegions = next
        monitor()
        do { try Vault.save(key + ".regions", next) } catch { failure = error.localizedDescription }
    }

    func stop() {
        probe?.cancel()
        probe = nil
        speakingAt = nil
        searching(false)
        manager.allowsBackgroundLocationUpdates = false
        manager.delegate = nil
        for region in manager.monitoredRegions where region.identifier.hasPrefix("air.") {
            manager.stopMonitoring(for: region)
        }
    }

    private func monitor() {
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        var regions = Dictionary(uniqueKeysWithValues: pins.map { ("air." + $0.id, $0.location) })
        if publicAlerts && publicMode != "off" && status == .authorizedAlways {
            let candidates = publicRegions.sorted { lhs, rhs in
                guard let current else { return lhs.key < rhs.key }
                return current.direction(to: lhs.value).meters < current.direction(to: rhs.value).meters
            }
            for (id, point) in candidates.prefix(max(0, 20 - pins.count)) { regions[id] = point }
        }
        for region in manager.monitoredRegions where region.identifier.hasPrefix("air.") && regions[region.identifier] == nil {
            manager.stopMonitoring(for: region)
        }
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return }
        for (id, point) in regions where !manager.monitoredRegions.contains(where: { $0.identifier == id }) {
            let region = CLCircularRegion(center: point.coordinate, radius: 110, identifier: id)
            manager.startMonitoring(for: region)
        }
    }

    func searching(_ enabled: Bool) {
        looking = enabled
        if !enabled {
            if speakingAt == nil && probe == nil {
                manager.stopUpdatingLocation()
                current = nil
            }
            manager.stopUpdatingHeading()
            heading = nil
            return
        }
        switch status {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            failure = nil
            manager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
        default: failure = "Allow location in Settings to find nearby agents."
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if looking { searching(true) }
        monitor()
    }

    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        if region.identifier.hasPrefix("air.public.") {
            guard publicAlerts, publicMode != "off", publicRegions[region.identifier] != nil else { return }
            let id = String(region.identifier.dropFirst("air.public.".count))
            guard nearby != id else { return }
            nearby = id
            if UIApplication.shared.applicationState != .active {
                let content = UNMutableNotificationContent()
                content.title = "Air Agents"
                content.body = publicMode == "ask" ? "Open Places to review a nearby public agent." : "A public agent is nearby."
                content.sound = .default
                Task {
                    do {
                        try await UNUserNotificationCenter.current().add(.init(identifier: region.identifier,
                            content: content, trigger: nil))
                    } catch { failure = error.localizedDescription }
                }
            }
            return
        }
        guard !looking || UIApplication.shared.applicationState != .active else { return }
        probe?.cancel()
        manager.allowsBackgroundLocationUpdates = status == .authorizedAlways
        manager.startUpdatingLocation()
        probe = Task {
            do { try await Task.sleep(for: .seconds(50)) } catch { return }
            manager.allowsBackgroundLocationUpdates = false
            probe = nil
            if !looking && speakingAt == nil { manager.stopUpdatingLocation() }
        }
    }

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        if region.identifier.hasPrefix("air.public.") {
            if nearby == String(region.identifier.dropFirst("air.public.".count)) { nearby = nil }
            return
        }
        let id = String(region.identifier.dropFirst(4))
        arrivals.removeValue(forKey: id)
        if arrival?.id == id { arrival = nil }
        if speakingAt?.id == id { departed = speakingAt }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.headingAccuracy >= 0 else { return }
        heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last, last.horizontalAccuracy >= 0, abs(last.timestamp.timeIntervalSinceNow) < 20 else { return }
        failure = nil
        let position = Location(last.coordinate.latitude, last.coordinate.longitude)
        current = position
        accuracy = last.horizontalAccuracy
        for pin in pins {
            if arrivals[pin.id, default: Arrival()].update(distance: position.direction(to: pin.location).meters,
                accuracy: accuracy, speed: last.speed, at: last.timestamp.timeIntervalSince1970) {
                arrival = pin
                if UIApplication.shared.applicationState != .active {
                    let content = UNMutableNotificationContent()
                    content.title = "Air Agents"
                    content.body = "An agent at your place is ready."
                    content.sound = .default
                    Task {
                        do {
                            try await UNUserNotificationCenter.current().add(.init(identifier: "place." + pin.id,
                                content: content, trigger: nil))
                        } catch { failure = error.localizedDescription }
                    }
                }
            } else if arrivals[pin.id]?.inside == false {
                if arrival?.id == pin.id { arrival = nil }
                if speakingAt?.id == pin.id && accuracy <= 80 && position.direction(to: pin.location).meters > 120 {
                    departed = pin
                }
            }
        }
        if looking && publicMode != "off" {
            if lastSelection == nil || (lastSelection?.direction(to: position).meters ?? 0) > 500 {
                updatePublicRegions()
            }
            nearby = catalog.first { !$0.mine && accuracy <= 80 && position.direction(to: $0.location).meters <= 90 }?.id
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        failure = error.localizedDescription
    }

    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        failure = error.localizedDescription
    }

    func angle(_ spot: Location) -> Double {
        guard let current, let heading else { return 0 }
        return (current.direction(to: spot).degrees - heading + 540).truncatingRemainder(dividingBy: 360) - 180
    }
}

struct PlaceMonitor: ViewModifier {
    let ownerId: String
    @State private var locator = Locator()
    @State private var invitation: Pin?
    @Environment(Client.self) private var client
    @Environment(Model.self) private var model
    @Environment(Sound.self) private var sound

    func body(content: Content) -> some View {
        content.environment(locator)
            .task { await client.report { try locator.start(owner: ownerId) } }
            .onDisappear { locator.stop() }
            .alert("An agent is nearby", isPresented: Binding(get: { invitation != nil },
                   set: { if !$0 { invitation = nil } }), presenting: invitation) { pin in
                if let bot = model.bots.first(where: { $0.id == pin.botId }) {
                    Button("Talk to " + bot.name) {
                        locator.speakingAt = pin
                        model.draft = pin.description
                        model.conversation = bot
                    }
                }
                Button("Later", role: .cancel) { invitation = nil }
            } message: { pin in Text(pin.name + " · " + pin.description) }
            .onChange(of: locator.arrival?.id) {
                if let pin = locator.arrival,
                   model.conversation == nil, model.reviewing == nil, UIApplication.shared.applicationState == .active {
                    sound.tone([660,880], angle: locator.angle(pin.location))
                    invitation = pin
                }
            }
            .onChange(of: publicMode, initial: true) { locator.publicMode = publicMode }
            .onChange(of: model.conversation?.id) {
                if locator.speakingAt?.botId != model.conversation?.id {
                    locator.speakingAt = nil
                    sound.setPlaceVolume(1)
                }
            }
            .onChange(of: locator.current) { fade() }
            .onChange(of: locator.departed?.id) { closeVisit() }
            .onChange(of: locator.nearby) { chime() }
    }

    private var publicMode: String { model.loaded ? (model.preferences.publicMode ?? "ask") : "off" }

    private func chime() {
        guard UIApplication.shared.applicationState == .active,
              locator.nearby != nil, publicMode != "off",
              model.conversation == nil, model.reviewing == nil else { return }
        sound.tone([784,988,1175], angle: 0)
    }

    private func fade() {
        guard let pin = locator.speakingAt, model.conversation?.id == pin.botId,
              let current = locator.current, locator.accuracy <= 80 else { return }
        let distance = current.direction(to: pin.location).meters
        sound.setPlaceVolume(Float(max(0.35, min(1, (120 - distance) / 45))))
    }

    private func closeVisit() {
        guard let pin = locator.departed else { return }
        locator.speakingAt = nil
        locator.departed = nil
        invitation = nil
        sound.setPlaceVolume(1)
        if model.conversation?.id == pin.botId, model.reviewing == nil, !sound.recording,
           model.preferences.speakReplies == true, UIApplication.shared.applicationState == .active {
            sound.whenIdle("See you next time.", style: model.preferences.style(pin.botId))
        }
    }
}

struct PlacesView: View {
    @Environment(Locator.self) private var locator
    @Environment(Model.self) private var model
    @Environment(Client.self) private var client
    @State private var editing = false
    @State private var loaded = false
    @State private var loadingFailed = false
    @State private var savingMode = false
    @State private var mode = "ask"
    @State private var ask: PublicPlace?
    @State private var reviewed: String?

    var body: some View {
        NavigationStack {
            List {
                if let failure = locator.failure {
                    Text(failure)
                    Button("Retry") { locator.searching(true) }
                }
                Section("Your places") {
                    if locator.pins.isEmpty {
                        Label("Pin an agent to a place you go.", systemImage: "mappin.and.ellipse")
                    }
                    ForEach(locator.pins) { pin in
                        NavigationLink {
                            PlaceDetail(name: pin.name, location: pin.location) {
                                Text(pin.description)
                                if let bot = model.bots.first(where: { $0.id == pin.botId }) {
                                    Button("Talk to " + bot.name) {
                                        if locator.arrival?.id == pin.id { locator.speakingAt = pin }
                                        model.draft = pin.description
                                        model.conversation = bot
                                    }
                                }
                            }
                        } label: {
                            row(pin.name, pin.description, pin.location)
                        }
                        .swipeActions {
                            AsyncButton("Remove") { try locator.save(locator.pins.filter { $0.id != pin.id }) }
                        }
                    }
                    if model.bots.isEmpty {
                        Text("Add an agent in Agents to get started.").foregroundStyle(.secondary)
                    } else {
                        Button("Pin here", systemImage: "plus") { editing = true }
                    }
                }
                Section("Around you · Public") {
                    Picker("Passing an agent", selection: $mode) {
                        Text("Ask me").tag("ask")
                        Text("Chime only").tag("chime")
                        Text("Off").tag("off")
                    }
                    .disabled(savingMode)
                    if mode != "off" && (locator.status == .authorizedAlways || locator.publicAlerts) {
                        Toggle("Notify me in the background", isOn: Binding(
                            get: { locator.publicAlerts },
                            set: { enabled in
                                do { try locator.enablePublicAlerts(enabled) }
                                catch { locator.failure = error.localizedDescription }
                            }
                        )).disabled(!locator.publicAlerts && locator.pins.count >= 20)
                        Text("Uses spare region slots after private pins for nearby public spots within 5 km. Refresh here when you travel. Your location stays on this device.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if locator.current == nil { Button("Find nearby agents") { locator.searching(true) } }
                    if loadingFailed {
                        AsyncButton("Retry loading public agents") { try await refresh() }
                    } else if !loaded { Skeleton() }
                    ForEach(publicSpots) { spot in
                        NavigationLink {
                            PlaceDetail(name: spot.name, location: spot.location) { publicActions(spot) }
                        } label: { row(spot.name, spot.description, spot.location) }
                    }
                    if loaded && locator.current != nil && publicSpots.isEmpty { Text("No nearby public agents.").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Places")
            .sheet(isPresented: $editing) { AddPlace() }
            .sheet(item: $ask) { spot in
                NavigationStack { List { publicActions(spot) }.navigationTitle(spot.name) }
            }
            .task {
                mode = model.preferences.publicMode ?? "ask"
                if locator.status != .notDetermined { locator.searching(true) }
                await client.report { try await refresh() }
            }
            .refreshable { await client.report { try await refresh() } }
            .onDisappear { locator.searching(false) }
            .onChange(of: locator.nearby) {
                if mode == "ask" && !editing {
                    ask = publicSpots.first { $0.id == locator.nearby }
                }
            }
            .onChange(of: mode) {
                guard mode != (model.preferences.publicMode ?? "ask") else { return }
                var prefs = model.preferences
                prefs.publicMode = mode
                savingMode = true
                Task {
                    defer { savingMode = false }
                    do { try await model.save(prefs, client) }
                    catch {
                        mode = model.preferences.publicMode ?? "ask"
                        client.error = error.localizedDescription
                    }
                }
            }
        }
    }

    private func refresh() async throws {
        do {
            locator.catalog = try await client.get("places")
            loaded = true
            loadingFailed = false
        } catch {
            loadingFailed = true
            throw error
        }
    }

    private var publicSpots: [PublicPlace] {
        locator.catalog.filter { spot in
            spot.mine || (locator.current?.direction(to: spot.location).meters ?? .infinity) <= 5000
        }
    }

    @ViewBuilder private func publicActions(_ spot: PublicPlace) -> some View {
        Text(spot.mine ? "Public · made by you" : "Public · made by someone else").foregroundStyle(.secondary)
        Text(spot.description)
        if spot.mine {
            AsyncButton("Unpublish") {
                _ = try await client.data("places/\(spot.id)", "DELETE")
                locator.catalog.removeAll { $0.id == spot.id }
            }.disabled(!locator.catalog.contains { $0.id == spot.id })
        } else {
            Text("Review these instructions before adding this agent to your account.")
            Text(spot.instructions).fixedSize(horizontal: false, vertical: true)
            Toggle("I reviewed the instructions", isOn: Binding(
                get: { reviewed == spot.id }, set: { reviewed = $0 ? spot.id : nil }
            ))
            AsyncButton("Add to Agents") {
                let bot: Bot = try await client.get("places/\(spot.id)/join", "POST", ["instructions":spot.instructions])
                model.bots.append(bot)
                ask = nil
            }.disabled(reviewed != spot.id || model.bots.contains(where: { $0.name == spot.name }))
        }
    }

    private func row(_ name: String, _ description: String, _ location: Location) -> some View {
        VStack(alignment: .leading) {
            Text(name)
            Text(description).lineLimit(1).foregroundStyle(.secondary)
            if let current = locator.current {
                Text(locator.accuracy > 80 ? "Nearby" : "\(Int(current.direction(to: location).meters)) m").font(.caption)
            }
        }.frame(minHeight: 44)
    }
}

private struct PlaceDetail<Actions: View>: View {
    let name: String
    let location: Location
    @ViewBuilder let actions: () -> Actions
    @Environment(Locator.self) private var locator
    @Environment(Sound.self) private var sound
    @State private var finding = false
    @State private var milestone: Int?

    var body: some View {
        List {
            Map {
                Marker(name, coordinate: location.coordinate)
                MapCircle(center: location.coordinate, radius: 90).foregroundStyle(.black.opacity(0.1))
                UserAnnotation()
            }.frame(height: 230)
            if let current = locator.current {
                let distance = current.direction(to: location).meters
                HStack {
                    Image(systemName: "arrow.up").rotationEffect(.degrees(locator.angle(location)))
                        .accessibilityHidden(true)
                    Text(locator.accuracy > 80 ? "Nearby" : "\(Int(distance)) metres")
                    Spacer()
                    Button(finding ? "Stop" : "Find") { finding.toggle() }
                        .disabled(locator.heading == nil)
                }
            }
            actions()
        }
        .navigationTitle(name)
        .task(id: finding) {
            guard finding else { return }
            milestone = nil
            while !Task.isCancelled, let current = locator.current {
                let distance = Int(current.direction(to: location).meters)
                let bucket = [10,25,50,100,250,500,1000].first { distance <= $0 } ?? 5000
                let bearing = locator.angle(location)
                if milestone != bucket && locator.accuracy <= 80 {
                    milestone = bucket
                    var style = Appearance.defaults(name)
                    style.angle = bearing
                    sound.say("About \(distance) metres", style: style)
                } else {
                    let facing = abs(bearing - sound.yaw).truncatingRemainder(dividingBy: 360)
                    sound.tone([min(facing,360-facing) < 15 ? 990 : 660], angle: bearing, haptic: false)
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onDisappear { if finding { sound.silence() } }
    }
}

private struct AddPlace: View {
    @Environment(Locator.self) private var locator
    @Environment(Client.self) private var client
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var prompt = ""
    @State private var botId = ""
    @State private var publish = false
    @State private var acknowledged = false
    @State private var selected: Location?

    private struct Listing: Encodable {
        let name, description, instructions: String
        let latitude, longitude: Double
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Spot") {
                    TextField("Name", text: $name)
                    Menu("Suggestions") {
                        ForEach(["Home","Work","Gym","Grocery store"], id: \.self) { option in
                            Button(option) { name = option }
                        }
                    }
                    if let point = selected ?? locator.current {
                        MapReader { reader in
                            Map {
                                Marker("Here",coordinate: point.coordinate)
                                MapCircle(center: point.coordinate, radius: 90)
                                    .foregroundStyle(.black.opacity(0.1))
                            }.frame(height: 180)
                            .onTapGesture { tap in
                                if let spot = reader.convert(tap, from: .local) {
                                    selected = Location(spot.latitude, spot.longitude)
                                    acknowledged = false
                                }
                            }
                        }
                        Text("Tap the map to move the pin.").foregroundStyle(.secondary)
                        if publish {
                            Text(String(format: "%.6f, %.6f", point.latitude, point.longitude)).monospacedDigit()
                        }
                    } else {
                        Button("Use current location") { locator.searching(true) }
                        if let failure = locator.failure { Text(failure) }
                    }
                }
                if model.bots.isEmpty {
                    Text("Create an agent in Agents first.")
                } else {
                    Picker("Agent", selection: $botId) {
                        Text("Choose").tag("")
                        ForEach(model.bots) { bot in Text(bot.name).tag(bot.id) }
                    }
                    TextField("What should it tell you?", text: $prompt, axis: .vertical)
                    Toggle("Publish for others", isOn: $publish)
                }
                if let bot = model.bots.first(where: { $0.id == botId }) {
                    if publish {
                        if bot.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Give this agent instructions before publishing it.")
                        } else { Text(bot.instructions) }
                        Toggle("I understand the precise location, name, description and all instructions above will be public.", isOn: $acknowledged)
                    } else {
                        if locator.pins.count >= 20 { Text("Remove a private pin before adding another.") }
                        Text("Always location lets this agent knock on arrival while the app is closed. Your private pin stays on this phone.")
                    }
                    AsyncButton(publish ? "Publish here" : "Pin here") {
                        guard let point = selected else { throw Issue("Location unavailable.") }
                        if publish {
                            guard acknowledged else { throw Issue("Review the publication first.") }
                            let listing = Listing(name: name, description: prompt, instructions: bot.instructions,
                                                  latitude: point.latitude, longitude: point.longitude)
                            let result: ObjectID = try await client.get("places", "POST", listing)
                            locator.catalog.append(.init(id: result.id, name: listing.name,
                                description: listing.description, instructions: listing.instructions,
                                latitude: point.latitude, longitude: point.longitude, mine: true))
                            dismiss()
                        } else {
                            guard locator.pins.count < 20 else { throw Issue("Remove a pin before adding another.") }
                            try locator.save(locator.pins + [Pin(name: name, description: prompt, botId: bot.id, location: point)])
                            dismiss()
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              selected == nil ||
                              (publish ? !acknowledged || bot.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 120 || prompt.count > 500 : locator.pins.count >= 20))
                }
            }
            .navigationTitle("When I arrive")
            .toolbar { Button("Cancel") { dismiss() } }
            .onChange(of: locator.current, initial: true) {
                if selected == nil && locator.accuracy <= 80 { selected = locator.current }
            }
            .onChange(of: botId) { acknowledged = false }
            .onChange(of: name) { acknowledged = false }
            .onChange(of: prompt) { acknowledged = false }
            .onChange(of: model.bots.first(where: { $0.id == botId })?.instructions) { acknowledged = false }
            .onChange(of: publish) { acknowledged = false }
        }
    }
}
