import SwiftUI
@preconcurrency import AVFoundation
@preconcurrency import Speech
import CoreMotion
import AirAgentsCore

/// A single mono source passes through the environment's headphone renderer.
@MainActor @Observable final class Sound {
    private let audio = AVAudioEngine()
    private let stage = AVAudioEnvironmentNode()
    private let player = AVAudioPlayerNode()
    private let speech = AVSpeechSynthesizer()
    private let motion = CMHeadphoneMotionManager()
    private let microphone = AVAudioEngine()
    private var recognition: SFSpeechRecognitionTask?
    private var detector = HeadInput()
    private var generation = UUID()
    private var queued = [(String,Appearance)]()
    private var scheduled = 0
    private var rendering = false
    var recording = false
    var transcript = ""
    var error: String?
    var gesture: AirAgentsCore.Gesture?
    var yaw = 0.0
    var lastText = ""
    private var lastStyle = Appearance.defaults("")
    private var target = 0.0

    init() {
        audio.attach(stage)
        audio.attach(player)
        audio.connect(stage, to: audio.mainMixerNode, format: nil)
        player.renderingAlgorithm = .HRTF
    }

    func startMotion(_ enabled: Bool) {
        motion.stopDeviceMotionUpdates()
        yaw = 0
        detector = HeadInput()
        guard enabled, motion.isDeviceMotionAvailable else { return }
        motion.startDeviceMotionUpdates(to: .main) { [weak self] sample, error in
            guard let attitude = sample?.attitude, let time = sample?.timestamp else {
                let message = error?.localizedDescription
                Task { @MainActor in self?.error = message }
                return
            }
            let (yaw, pitch, roll) = (-attitude.yaw, attitude.pitch, attitude.roll)
            Task { @MainActor in
                guard let self else { return }
                self.yaw = yaw * 180 / .pi
                self.stage.listenerAngularOrientation = .init(yaw: Float(self.yaw), pitch: 0, roll: 0)
                if let input = self.detector.sample(yaw: yaw, pitch: pitch, roll: roll, time: time) { self.gesture = input }
            }
        }
    }

    private func play(_ source: AVAudioPCMBuffer) {
        do {
            let buffer: AVAudioPCMBuffer
            if source.format.commonFormat == .pcmFormatFloat32 && source.format.channelCount == 1 {
                buffer = source
            } else {
                guard let format = AVAudioFormat(standardFormatWithSampleRate: source.format.sampleRate, channels: 1),
                      let converter = AVAudioConverter(from: source.format, to: format),
                      let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: source.frameLength) else {
                    throw Issue("Unable to render this voice in spatial audio.")
                }
                try converter.convert(to: converted, from: source)
                buffer = converted
            }
            if !audio.isRunning || player.outputFormat(forBus: 0) != buffer.format {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [.duckOthers])
                try session.setActive(true)
                audio.stop()
                audio.disconnectNodeOutput(player)
                audio.connect(player, to: stage, format: buffer.format)
                try audio.start()
            }
            let radians = target * .pi / 180
            player.position = .init(x: Float(sin(radians)), y: 0, z: -Float(cos(radians)))
            let ticket = generation
            scheduled += 1
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, ticket == self.generation else { return }
                    self.scheduled -= 1
                    self.finishedChunk()
                }
            }
            player.play()
        } catch { silence(); self.error = error.localizedDescription }
    }

    private func finishedChunk() {
        guard !rendering, scheduled == 0 else { return }
        releaseSession()
        if !queued.isEmpty {
            let line = queued.removeFirst()
            speak(line.0, style: line.1)
        }
    }

    private func releaseSession() {
        player.stop()
        audio.stop()
        do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        catch { self.error = error.localizedDescription }
    }

    func silence() {
        generation = UUID()
        scheduled = 0
        rendering = false
        queued.removeAll()
        speech.stopSpeaking(at: .immediate)
        if audio.isRunning { releaseSession() }
    }

    func say(_ text: String, style: Appearance) {
        guard !text.isEmpty, !recording else { return }
        silence()
        speak(text,style:style)
    }

    func briefing(_ lines: [(String,Appearance)]) {
        guard !lines.isEmpty, !recording else { return }
        silence()
        queued = Array(lines.dropFirst())
        speak(lines[0].0,style:lines[0].1)
    }

    private func speak(_ text:String, style:Appearance) {
        rendering = true
        lastText = text
        lastStyle = style
        target = style.angle
        let phrase = AVSpeechUtterance(string: text)
        if let id = style.voice { phrase.voice = AVSpeechSynthesisVoice(identifier: id) }
        let ticket = generation
        speech.write(phrase, toBufferCallback: Self.render { [weak self] buffer in
            guard self?.generation == ticket else { return }
            if buffer.frameLength <= 1 {
                self?.rendering = false
                self?.finishedChunk()
            } else { self?.play(buffer) }
        })
    }

    nonisolated private static func render(_ consume: @escaping @MainActor @Sendable (AVAudioPCMBuffer) -> Void) -> AVSpeechSynthesizer.BufferCallback {
        { sample in
            guard let buffer = sample as? AVAudioPCMBuffer else { return }
            Task { @MainActor in consume(buffer) }
        }
    }

    func waitUntilQuiet() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while rendering || scheduled > 0 {
            guard ContinuousClock.now < deadline else { throw Issue("Speech playback timed out.") }
            try await Task.sleep(for: .milliseconds(60))
        }
        try Task.checkCancellation()
    }

    func setPlaceVolume(_ volume: Float) {
        player.volume = min(1, max(0, volume))
    }

    func whenIdle(_ text: String, style: Appearance) {
        guard !recording else { return }
        if rendering || scheduled > 0 {
            queued.append((text,style))
        } else {
            say(text, style: style)
        }
    }

    func repeatLast() { say(lastText, style: lastStyle) }

    func tone(_ notes: [Double], angle: Double, haptic: Bool = true) {
        guard !recording, !rendering, !audio.isRunning, !AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint,
              let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(notes.count * 4410)),
              let samples = buffer.floatChannelData?[0] else { return }
        silence()
        target = angle
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            let t = Double(i % 4410) / 44100
            samples[i] = Float(0.15 * sin(2 * .pi * notes[i / 4410] * t) * sin(.pi * t * 10))
        }
        if haptic { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        play(buffer)
    }

    func stopRecording() {
        guard recording else { return }
        recording = false
        microphone.stop()
        microphone.inputNode.removeTap(onBus: 0)
        recognition?.cancel()
        recognition = nil
        releaseSession()
    }

    func dictate() async throws {
        guard !recording else { return }
        let pending = generation
        guard await AVAudioApplication.requestRecordPermission() else { throw Issue("Allow microphone access in Settings.") }
        let permission = await withCheckedContinuation { callback in
            SFSpeechRecognizer.requestAuthorization { callback.resume(returning: $0) }
        }
        guard pending == generation && !recording else { return }
        guard permission == .authorized, let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { throw Issue("Speech recognition unavailable.") }
        silence()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true)
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        let input = microphone.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else { throw Issue("No microphone available.") }
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.capture(request))
        recording = true
        do { try microphone.start() } catch { stopRecording(); throw error }
        transcript = ""
        let ticket = generation
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, failure in
            let text = result?.bestTranscription.formattedString
            let done = result?.isFinal == true
            Task { @MainActor in
                guard let self, self.recording, self.generation == ticket else { return }
                if let text { self.transcript = text }
                if let failure { self.error = failure.localizedDescription }
                if done || failure != nil { self.stopRecording() }
            }
        }
    }

    nonisolated private static func capture(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer, _ in request.append(buffer) }
    }
}
