import Accelerate
import AVFoundation
import AVKit
import SwiftUI

@MainActor
final class MicProbe: ObservableObject {
    @Published var showPicker = false
    @Published private(set) var status = "Click the field to test the iPhone microphone."
    @Published private(set) var available = false
    @Published private(set) var listening = false
    @Published private(set) var level: Float = 0
    @Published private(set) var history = [String]()
    @Published private(set) var busy = false

    private let audio = AVAudioSession.sharedInstance()
    private var engine: AVAudioEngine?
    private var trial = Trial()
    private var work: Task<Void, Never>?
    private var round = 0
    private var activated = false
    private var lastAvailability: Bool?
    private var foreground = false
    private let log = URL.cachesDirectory.appending(path: "mic-check.log")

    init() {
        if let previous = try? String(contentsOf: log, encoding: .utf8) {
            history = previous.components(separatedBy: "\n").suffix(80).filter { !$0.isEmpty }
        }
        note("Mic Check started")
    }

    private func note(_ event: String) {
        let line = Date.now.formatted(date: .omitted, time: .standard) + "   " + event
        history = Array((history + [line]).suffix(80))
        try? history.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
    }

    private var port: AVAudioSessionPortDescription? {
        audio.availableInputs?.first { $0.portType == .continuityMicrophone }
    }

    private var onContinuity: Bool {
        audio.currentRoute.inputs.contains { $0.portType == .continuityMicrophone }
    }

    func scene(_ phase: ScenePhase) {
        foreground = phase == .active
        if phase == .background {
            if busy { end("App left the screen") }
            note("App in background")
        } else if phase == .active {
            note("App in foreground")
            do {
                // A playback-only session hides available microphone inputs.
                if audio.category != .playAndRecord { try audio.setCategory(.playAndRecord) }
                refresh()
            } catch { fail(error) }
        } else if listening {
            end("Stopped while inactive")
        }
    }

    func refresh() {
        guard foreground else { return }
        let found = port != nil
        if found != lastAvailability {
            lastAvailability = found
            available = found
            note(found ? "Continuity mic available" : "Continuity mic unavailable")
        }
        if listening && !onContinuity { end("Microphone disconnected") }
    }

    func click() {
        if busy { end("Cancelled"); return }
        busy = true
        round += 1
        trial = Trial()
        note("Field clicked")
        status = "Checking the microphone…"
        work = Task {
            if AVAudioApplication.shared.recordPermission == .undetermined {
                trial.askedPermission = true
                note("Requested microphone permission")
                _ = await AVAudioApplication.requestRecordPermission()
            }
            guard await waitForScreen() else { return }
            guard AVAudioApplication.shared.recordPermission == .granted else {
                end("Allow the microphone in Apple TV Settings and try again.")
                return
            }
            refresh()
            if port != nil {
                await capture()
            } else if AVContinuityDevicePickerViewController.isSupported {
                trial.usedPicker = true
                note("Opening device picker")
                status = "Select your profile and confirm on your iPhone."
                showPicker = true
            } else {
                end("Continuity is unavailable on this Apple TV.")
            }
        }
    }

    func pickerResult(_ device: AVContinuityDevice?) {
        guard busy, trial.usedPicker else { return }
        guard device != nil else { end("Connection cancelled"); return }
        note("Device connected")
        status = "Waiting for the iPhone microphone…"
        work = Task { await capture() }
    }

    // Both system prompts may finish before the TV returns control to the app.
    private func waitForScreen() async -> Bool {
        for _ in 0..<100 {
            if Task.isCancelled { return false }
            if foreground { return true }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return false }
        }
        end("Click again when the app is visible.")
        return false
    }

    private func capture() async {
        do {
            guard await waitForScreen() else { return }
            // The picker can return before tvOS publishes the audio port.
            for _ in 0..<50 {
                if port != nil && foreground { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
            guard let input = port, foreground else { end("No Continuity microphone appeared."); return }
            try audio.setActive(true)
            activated = true
            if !onContinuity { try audio.setPreferredInput(input) }
            for _ in 0..<30 {
                if onContinuity && foreground { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
            guard onContinuity, foreground else { end("Could not select the Continuity microphone."); return }
            let device = AVAudioEngine()
            let node = device.inputNode
            let inputFormat = node.inputFormat(forBus: 0)
            let format = node.outputFormat(forBus: 0)
            guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0,
                  format.channelCount > 0, format.sampleRate > 0 else {
                end("The iPhone did not provide an audio format.")
                return
            }
            let id = round
            node.installTap(onBus: 0, bufferSize: 2048, format: nil, block: Self.meter { [weak self] peak, time in
                Task { @MainActor in
                    guard let self, self.round == id, self.listening, self.onContinuity else { return }
                    self.trial.received(peak: peak, at: time)
                    self.level = min(1, sqrt(peak) * 2.5)
                }
            })
            engine = device
            try device.start()
            listening = true
            status = "Listening for four seconds. Say a few words."
            try await Task.sleep(for: .seconds(4))
            guard onContinuity else { end("Microphone disconnected"); return }
            end(trial.result)
        } catch is CancellationError {
            // end() already released the engine and deactivated this session.
        } catch { fail(error) }
    }

    // Never pass a buffer off the audio callback thread or keep any audio.
    private nonisolated static func meter(_ report: @escaping @Sendable (Float, TimeInterval) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            var peak: Float = 0
            vDSP_maxmgv(samples, vDSP_Stride(buffer.stride), &peak, vDSP_Length(buffer.frameLength))
            report(peak, ProcessInfo.processInfo.systemUptime)
        }
    }

    func interrupt() {
        if listening { end("Audio interrupted") }
    }

    private func fail(_ error: Error) {
        let ns = error as NSError
        end("Microphone error \(ns.domain) \(ns.code)")
    }

    private func end(_ message: String) {
        work?.cancel()
        work = nil
        listening = false
        busy = false
        level = 0
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        if activated {
            do { try audio.setActive(false, options: .notifyOthersOnDeactivation) }
            catch { note("Audio session did not deactivate") }
            activated = false
        }
        status = message
        note(message)
        refresh()
    }
}
