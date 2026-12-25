import AVFoundation
import GameController
import SwiftUI

/// Runs the normal tvOS keyboard with no recorder and no Continuity picker.
/// A change in the set of audio inputs is a lead to investigate, not proof
/// that the app can read the Siri Remote's microphone.
struct RemoteCheck: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> RemoteController { RemoteController() }
    func updateUIViewController(_ controller: RemoteController, context: Context) {}
}

private final class RemoteField: UITextField {
    var event: ((String) -> Void)?

    override func dictationRecordingDidEnd() { event?("Dictation ended") }
    override func dictationRecognitionFailed() { event?("Dictation failed") }

    override func insertDictationResult(_ dictationResult: [UIDictationPhrase]) {
        let count = dictationResult.reduce(0) { $0 + ($1.alternativeInterpretations?.count ?? 0) }
        event?("Dictation phrases \(dictationResult.count) · alternatives \(count)")
        super.insertText(dictationResult.map(\.text).joined())
    }

    override func insertText(_ text: String, alternatives: [String], style: UITextAlternativeStyle) {
        event?("Text alternatives \(alternatives.count)")
        super.insertText(text)
    }
}

final class RemoteController: UIViewController, UITextFieldDelegate {
    private let field = RemoteField()
    private let results = UILabel()
    private let session = AVAudioSession.sharedInstance()
    private let accessoryOnly = CommandLine.arguments.contains("--accessory")
    private lazy var file = URL.cachesDirectory.appending(path: accessoryOnly ? "accessory-check.log" : "remote-check.log")
    private var lines = [String]()
    private var timer: Timer?
    private var active = false
    private var previous = ""
    private var gotText = false
    private var checks = 0
    private var lastCheck: TimeInterval?
    private var longestGap = 0.0
    private var start = 0.0
    private let extended = CommandLine.arguments.contains("--extended")
    private var bluetooth: ConnectedRemote?
    private var discovery: AVCaptureDevice.DiscoverySession?
    private var nextCheck = 0.0
    private var lastCaptureCount: Int?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.03, green: 0.10, blue: 0.14, alpha: 1)
        let title = UILabel()
        title.text = extended ? "Siri Remote connection test" : "Siri Remote mic test"
        title.font = .preferredFont(forTextStyle: .title1)
        let help = UILabel()
        help.text = "Hold the Siri button, say a short phrase, then press Back.\nMic Check saves diagnostic events only. No speech or text is saved."
        if accessoryOnly {
            title.text = "Siri Remote connection check"
            help.text = "Checking Bluetooth and audio availability. No need to speak."
            field.isHidden = true
        }
        help.numberOfLines = 2
        help.font = .preferredFont(forTextStyle: .title3)
        field.placeholder = "Dictate a test phrase"
        field.delegate = self
        field.event = { [weak self] event in self?.sample(event) }
        field.addTarget(self, action: #selector(textChanged), for: .editingChanged)
        results.numberOfLines = 9
        results.font = .monospacedSystemFont(ofSize: 27, weight: .regular)
        results.textColor = .systemMint
        let stack = UIStackView(arrangedSubviews: [title, help, field, results])
        stack.axis = .vertical
        stack.spacing = 35
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 160),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -160),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 110),
            results.heightAnchor.constraint(equalToConstant: 330)
        ])
        let center = NotificationCenter.default
        for name in [AVAudioSession.routeChangeNotification, AVAudioSession.interruptionNotification,
                     UIApplication.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(change(_:)), name: name, object: nil)
        }
    }

    override var preferredFocusEnvironments: [UIFocusEnvironment] { [field] }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard lines.isEmpty else { return }
        if accessoryOnly {
            checkIdleDevices()
        } else if extended {
            start = ProcessInfo.processInfo.systemUptime
            log("Checking existing Bluetooth connections")
            let check = ConnectedRemote { [weak self] in self?.log($0) }
            bluetooth = check
            check.start { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard let self, self.view.window != nil else { return }
                    self.field.becomeFirstResponder()
                }
            }
        } else {
            field.becomeFirstResponder()
        }
    }

    private func checkIdleDevices() {
        start = ProcessInfo.processInfo.systemUptime
        log("Checking before the keyboard opens")
        for category in [AVAudioSession.Category.record, .playAndRecord] {
            do {
                try session.setCategory(category, mode: .default, options: [.allowBluetoothHFP])
                sample(category.rawValue)
                try session.setActive(true)
                sample("Active")
                try session.setActive(false)
            } catch { log("Audio \(category.rawValue) · \((error as NSError).code)") }
        }
        log(AVCaptureDevice.default(for: .audio) == nil ? "No default audio capture device" : "Default audio device present")
        let check = ConnectedRemote(identify: true) { [weak self] event in self?.log(event) }
        bluetooth = check
        check.start {}
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.bluetooth?.stop()
            self?.bluetooth = nil
            self?.log("Finished · Press Back to leave")
        }
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        guard timer == nil else { return }
        if bluetooth == nil {
            start = ProcessInfo.processInfo.systemUptime
            lines.removeAll()
            if extended {
                bluetooth = ConnectedRemote { [weak self] in self?.log($0) }
                bluetooth?.start {}
            }
        }
        previous = ""
        lastCheck = nil
        longestGap = 0
        checks = 0
        gotText = false
        nextCheck = 0
        lastCaptureCount = nil
        log("Keyboard opened · tvOS " + UIDevice.current.systemVersion)
        let profiles = GCController.controllers().map { controller in
            controller.productCategory + " " + controller.physicalInputProfile.buttons.keys.sorted().joined(separator: ",")
        }
        log("Controllers " + (profiles.isEmpty ? "none reported" : profiles.joined(separator: " / ")))
        if extended {
            discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
            for (category, mode) in [(AVAudioSession.Category.record, AVAudioSession.Mode.default),
                                     (.playAndRecord, .default)] {
                do {
                    try session.setCategory(category, mode: mode, options: [.allowBluetoothHFP])
                    sample(category.rawValue)
                } catch { log("Category error \(category.rawValue) · \((error as NSError).code)") }
            }
        }
        do {
            try session.setCategory(.playAndRecord, mode: extended ? .voiceChat : .default, options: [.allowBluetoothHFP])
            sample(extended ? "Voice chat" : "Bluetooth hands-free enabled")
            try session.setActive(true)
            active = true
            sample("Session active")
        } catch {
            log("Session setup error " + String((error as NSError).code))
        }
        let poll = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.elapsed >= 120 { self.stop("Time limit") }
                else { self.sample() }
            }
        }
        timer = poll
        RunLoop.main.add(poll, forMode: .common)
    }

    @objc private func textChanged() { sample() }

    @objc nonisolated private func change(_ notification: Notification) {
        // AVAudioSession can post notifications off the main queue.
        let name = notification.name
        DispatchQueue.main.async { [weak self] in
            guard let self, self.timer != nil else { return }
            if name == UIApplication.didEnterBackgroundNotification { self.stop("App backgrounded") }
            else { self.sample(name == AVAudioSession.routeChangeNotification ? "Route event" : "Interruption event") }
        }
    }

    private var elapsed: TimeInterval { ProcessInfo.processInfo.systemUptime - start }

    private func sample(_ event: String? = nil) {
        let now = elapsed
        if extended && (now >= nextCheck || event != nil) {
            nextCheck = now + 0.4
            bluetooth?.check()
            let count = discovery?.devices.count
            if count != lastCaptureCount {
                lastCaptureCount = count
                log("Capture microphones \(count ?? 0)")
            }
        }
        if let lastCheck { longestGap = max(longestGap, now - lastCheck) }
        lastCheck = now
        checks += 1
        let available = Self.types(session.availableInputs ?? [])
        let routed = Self.types(session.currentRoute.inputs)
        let snapshot = "Available \(available) · Routed \(routed) · Input \(session.isInputAvailable ? "yes" : "no")"
        if event != nil || snapshot != previous {
            log([event, snapshot].compactMap { $0 }.joined(separator: " · "))
            previous = snapshot
        }
        if !gotText && field.hasText {
            gotText = true
            log("Keyboard delivered text")
        }
    }

    private static func types(_ ports: [AVAudioSessionPortDescription]) -> String {
        let values = ports.map { $0.portType.rawValue }.sorted()
        return values.isEmpty ? "none" : values.joined(separator: ",")
    }

    func textFieldDidEndEditing(_ textField: UITextField) { stop("Keyboard closed") }

    private func stop(_ reason: String) {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        sample(reason)
        bluetooth?.stop()
        bluetooth = nil
        discovery = nil
        log("\(checks) checks · longest gap \(Int(longestGap * 1000)) ms")
        field.text = ""
        if active {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            active = false
        }
        if field.isFirstResponder { field.resignFirstResponder() }
    }

    private func log(_ text: String) {
        lines.append(String(format: "%6.2fs  ", elapsed) + text)
        if lines.count > 100 { lines.removeFirst() }
        results.text = lines.suffix(9).joined(separator: "\n")
        try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}
